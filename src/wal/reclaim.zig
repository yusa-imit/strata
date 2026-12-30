//! Deleting the segments of a log that nobody needs any more (ADR-0003 section 10), and the
//! checkpoint of a log that stands alone.
//!
//! `Reclaim.below` deletes segment `k` iff it is not the newest and `(k+1).first_lsn` is at or
//! below the LSN where a reader starts: then every frame in `k` is before that. Ascending, with a
//! directory sync after each deletion (skipped under `SyncPolicy.none`): nothing orders two
//! unsynced deletions, and a power cut that kept the later one and lost the earlier one would
//! leave a hole that no log may have. `Writer.live_count` is lowered after each one, so a
//! failure part-way keeps it true, and the next call goes on from there.
//!
//! `checkpoint.zig` uses it for a log beside a page file, where the page file names the start.
//! A log that stands alone, such as an append-only file with the commands of a server, names its
//! start itself. Its owner now and then writes all that it would get from a replay, a snapshot:
//!   1. `Writer.start_segment`, so that everything before can be deleted;
//!   2. the snapshot, in as many frames as it takes, the first one at some LSN `S`;
//!   3. `Reclaim.checkpoint(S)`: a `checkpoint` frame with `redo_lsn = S`, a sync, and then the
//!      deletion of the segments before `S`.
//! When it opens the log, `Recovery.find_start` returns `S`. A crash before the checkpoint frame
//! is durable leaves the old start with everything after it, among that a snapshot that is not
//! complete, which a replay has to pass over. A crash later leaves the new start, and perhaps
//! some old segments, which the next checkpoint deletes.
//!
//! The same three steps repair a log after a failed sync. Then `Writer.start_segment` leaves the
//! old segment behind as it is, and the writer takes frames again, but no `commit` succeeds until
//! step 3 is through: what the failed sync has lost could be anywhere before `S`, and a log with
//! damage in an older segment does not open.
//!
//! Allocation: none. The `Writer` is borrowed and must stay where it is. `checkpoint` is only for
//! the one who appends to it (`writer.zig`, thread-safety). `below` may run beside that one, but
//! nothing else here meanwhile.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const file = @import("../file/file.zig");
const platform = @import("../file/platform.zig");
const frame = @import("frame.zig");
const segment = @import("segment.zig");
const writer = @import("writer.zig");

pub const Lsn = frame.Lsn;
const Writer = writer.Writer;

pub const Error = segment.OpenError || Io.Dir.DeleteFileError || file.SyncError;
pub const CheckpointError = writer.AppendError || writer.SyncError || Error;

pub const Reclaim = struct {
    log: *Writer,
    /// A segment was deleted and the directory not yet synced.
    dir_dirty: bool,

    /// Binds the writer; no I/O, nothing allocated.
    pub fn init(log: *Writer) Reclaim {
        assert(log.live_count >= 1);
        assert(log.next_lsn >= frame.lsn_first);
        return .{ .log = log, .dir_dirty = false };
    }

    /// Notes in the log that its reader starts at `redo_lsn`, the LSN of a frame in it, makes that
    /// durable and deletes the segments before it. Returns how many. For a log without pages.
    ///
    /// After an error the old start still counts if `Writer.failed` is set; otherwise the new one
    /// may already be durable. Calling it again with the same `redo_lsn` is right in both cases,
    /// but a writer that has failed needs a new segment and snapshot first.
    pub fn checkpoint(self: *Reclaim, io: Io, redo_lsn: Lsn) CheckpointError!u32 {
        assert(redo_lsn >= frame.lsn_first);
        assert(redo_lsn <= self.log.last_lsn);
        const payload = frame.checkpoint_payload(redo_lsn);
        const lsn = try self.log.append(io, .checkpoint, &payload);
        assert(lsn > redo_lsn);
        try self.log.sync(io);
        const deleted = try self.below(io, redo_lsn);
        try self.log.end_repair(io);
        return deleted;
    }

    /// Deletes the segments wholly below `start_lsn`, oldest first, never the newest one. Returns
    /// how many. The caller guarantees that a reader of the log starts at `start_lsn` or later,
    /// whatever happens from now on: whoever names the start is durable. May be called again
    /// after an error; it syncs a directory left unsynced.
    pub fn below(self: *Reclaim, io: Io, start_lsn: Lsn) Error!u32 {
        assert(start_lsn >= frame.lsn_first);
        const log = self.log;
        assert(start_lsn <= @atomicLoad(Lsn, &log.next_lsn, .monotonic));
        const live = log.live(io); // Any that follow now are newer than `start_lsn`.
        var deleted: u32 = 0;
        for (live.newest - (live.count - 1)..live.newest) |oldest| {
            const index: u32 = @intCast(oldest);
            const next = index + 1;
            const is_last = next == live.newest;
            const end = if (is_last) live.newest_lsn else try self.first_lsn_of(io, next);
            if (end > start_lsn) break;
            var name: [segment.name_size]u8 = @splat(0);
            segment.format_name(index, &name);
            try log.dir.deleteFile(io, &name);
            log.segments_reclaimed(io, 1);
            self.dir_dirty = true;
            deleted += 1;
            try self.sync_names(io);
        }
        try self.sync_names(io); // A deletion an earlier call could not sync.
        assert(deleted < live.count);
        return deleted;
    }

    /// Makes a deletion durable, unless none is pending or the policy is `.none`.
    fn sync_names(self: *Reclaim, io: Io) file.SyncError!void {
        assert(self.log.options.segments_max >= 1);
        if (self.dir_dirty and self.log.options.sync_policy != .none) {
            try platform.sync_dir(io, self.log.dir);
        }
        self.dir_dirty = false;
    }

    /// The first LSN of live segment `index`, from its header. Not of the newest one, which the
    /// writer holds locked.
    fn first_lsn_of(self: *const Reclaim, io: Io, index: u32) segment.OpenError!Lsn {
        assert(index >= 1);
        const seg_options: segment.Options = .{
            .segments_max = self.log.options.segments_max,
            .sync_policy = self.log.options.sync_policy,
            .tail_rule = self.log.options.tail_rule,
        };
        const seg = try segment.Segment.open(io, self.log.dir, index, seg_options);
        defer seg.close(io);

        assert(seg.index == index);
        return seg.first_lsn;
    }
};

test {
    _ = @import("reclaim_test.zig"); // Contract tests live in their own file.
}
