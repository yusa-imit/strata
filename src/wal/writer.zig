//! WAL writer (ADR-0003 sections 5, 8 and 9): finds the end of a log directory through the
//! `Reader`, then appends frames at that end, one `append` call at a time, rotating to a new
//! segment when the next frame would not fit, and making them durable on `sync`.
//!
//! Invariants: the writer owns the exclusive lock (`Segment`) of the newest segment from `init`
//! until `deinit`; `next_lsn` is the LSN of the next frame and equals the current segment's
//! `first_lsn` plus its bytes after the header, `offset` being where that frame goes (the
//! file may be longer: a zero tail is unwritten space and is overwritten in place);
//! `last_lsn` is the LSN of the last frame appended or found at `init` (0 for none) and
//! `durable_lsn <= last_lsn` the LSN of the last frame known durable, inclusive and prefix
//! closed (section 9): it moves only after a `File.sync` of the segment returned, or after a
//! rotation synced the segment it left, or after `init` synced the newest segment it opened
//! (unless the policy is `.none`): a frame read back may never have been synced, so `init` of a
//! log that it finds syncs it, and the directory, before it counts the frames in it as durable.
//! `next_lsn < 2^63` always (`error.LsnExhausted` otherwise).
//! Zeros: with `Options.zeros_ahead` the writer puts zeros behind the log before it gets there,
//! because to write into a file is faster to sync than to make it longer (`zero_ahead`). They are
//! unwritten space for every reader, in older segments too (section 8).
//! Rotation (section 9): before an `n` byte frame, if the segment already holds a frame and
//! `offset + n > segment_bytes_max`, the writer syncs the segment, creates `index + 1` with
//! `first_lsn = next_lsn`, syncs the new file and then the directory, and only then writes the
//! frame; a lone frame may exceed the option. The next segment is created, and so locked,
//! before the previous one is closed, so there is no gap in the lock. `SegmentLimit` and
//! `SegmentIndexExhausted` are refused before any side effect.
//! Commit points: under `TailRule.commit_frames` a `commit` or `checkpoint` frame is written
//! only after every frame before it is durable, and the next frame only after it is, so `append`
//! syncs first when either is pending. A power cut therefore never keeps a commit point and
//! loses a frame before it, nor keeps a frame of the next group and loses the commit point.
//! Synced frames: under `TailRule.synced_frames` the log says how far it is durable: before the
//! first frame that follows a sync, `append` writes a `synced` frame with `durable_lsn`. It takes
//! an LSN of its own, so the frame asked for may not start at the old `next_lsn`; `settle` writes
//! it early, for a caller that needs the LSN before and goes on with `append_parts_settled`. No
//! sync is added. A segment starts without
//! one, because the reader knows that every older segment was durable; under `SyncPolicy.none`
//! there is none at all, as nothing is known to be on the disk.
//! Failures: a failed sync sets `failed`, and every later `append`, `sync` and `commit` returns
//! `error.Failed` without touching the files. It is never retried, because the kernel may have
//! dropped the dirty pages (section 9). Reopening the log is a way out, and so is a repair for a
//! caller that writes all it needs once more (`start_segment`). Any other error leaves the
//! writer as it was. A write that failed may have left a part of its frame behind the end of
//! the log; the next `append` writes over it, and until then it reads as a torn tail. So a
//! caller whose disk was full goes on when there is room again.
//! Opening: `init` reads the whole log through `Reader` (no `from_lsn` until recovery, item 7)
//! to learn the last LSN, and writes the end of it once more that the disk may not have
//! (`tail.zig`). A torn tail is `error.RecoveryRequired`: truncating it is recovery's job, so the
//! writer never repairs data. The one thing it replaces is a newest segment that
//! `Reader` calls `Unwritten` (empty or all zero, section 8): the crash happened while it was
//! being created and no frame was ever written to it, so it is deleted and created again with
//! the first LSN the log ends at; a newest segment with a partial non-zero header is
//! `RecoveryRequired` like any torn tail. Damage elsewhere is the reader's `Corrupted` or
//! `ChecksumMismatch`, passed through. Between the reader closing the log and the writer
//! locking its newest segment another process could append; one writer per directory is a
//! contract (the lock only makes a second concurrent writer fail with `WouldBlock`).
//! Allocation: `init` allocates the frame buffer (`frame_bytes_max`, one frame at a time; the
//! group commit item grows it into a batch) from the `gpa` it is given, plus the reader's
//! temporary allocations, freed before `init` returns. `append`, `sync` and `position` allocate
//! nothing, and no allocator is stored: `deinit` takes the same `gpa` back. `io` is per call
//! (ADR-0001). Thread-safety: one caller at a time appends (`append`, `append_parts`, `settle`,
//! `start_segment`, `sync`, `position`). `commit` may be called by anyone at any time, also while
//! that one appends (group commit, see `group_commit.zig`), and so may `live`, and
//! `segments_reclaimed` by the one who deletes segments. An `append` waits for a running sync
//! only where it rotates or, under `commit_frames`, where it syncs itself. Whoever commits says
//! up to which LSN, so it has to be told that by the one who appended. `deinit` overlaps nothing.
//! `commit` allocates nothing and has no batch buffer: `append` writes through, so
//! `group_commit_bytes_max` bounds the pending bytes a leader waits for, not a buffer.
//! Cost sketch: `init` reads the log once (see `reader.zig`); `append` is one CRC32C pass and
//! one positional write of the frame, plus a rotation (two syncs and a directory sync) once per
//! segment and, under `commit_frames`, one file sync before a commit point; `sync` is one file
//! sync, or nothing when the log is already durable.
//! Directory durability (ADR-0003 section 2 and open question 4): after every `Segment.create`
//! the directory is synced through `platform.sync_dir`, a free function in `file/` rather than
//! a `File` method, so a durable segment is also durable by name. Under `SyncPolicy.none`
//! nothing is synced, the directory included. Reclaim: the writer never deletes a segment;
//! `reclaim.zig` does, and tells the writer through `segments_reclaimed` so `live_count`
//! (and so `segments_max`) counts only live ones. The live segments are the contiguous indices
//! `oldest_index() .. current.index`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const file = @import("../file/file.zig");
const platform = @import("../file/platform.zig");
const frame = @import("frame.zig");
const group_commit = @import("group_commit.zig");
const reader = @import("reader.zig");
const segment = @import("segment.zig");
const tail_mod = @import("tail.zig");

pub const Lsn = frame.Lsn;
/// Where the next frame goes: segment index, byte offset in it, and its LSN.
pub const Position = reader.Position;

pub const Options = struct {
    /// Most live segments a log may hold, at least 1 (ADR-0003 section 1).
    segments_max: u32,
    /// One `durable_lsn` must mean one thing, so it is chosen once per log (section 9).
    sync_policy: file.SyncPolicy,
    /// When the writer syncs before a frame, and what the reader makes of a damaged tail.
    tail_rule: segment.TailRule,
    /// A segment that already holds a frame takes no frame that would end past this size.
    /// In `(segment_header_size, segment_bytes_limit - frame_bytes_max]`.
    segment_bytes_max: u64,
    /// LSN of the first frame of a log that `init` finds empty. Not `lsn_first` only for a log that
    /// goes on where an earlier one of the same pages ended (ADR-0006 section 3).
    start_lsn: Lsn = frame.lsn_first,
    /// How long the first committer of a batch waits for more committers before it syncs.
    /// Zero syncs at once.
    group_commit_window: Io.Duration = .zero,
    /// So many zeros are written behind the log at a time (see `Writer.zero_ahead`), once
    /// `zeros_after_syncs` syncs have been for fewer bytes than that. 0 writes none.
    zeros_ahead: u32 = 0,
    zeros_after_syncs: u32 = 8,
    /// Pending bytes (`next_lsn - durable_lsn`) at which the leader skips the window. At least
    /// `frame_bytes_max`, so one full frame never waits.
    group_commit_bytes_max: u32 = frame.frame_bytes_max,
};

const LogError = file.OpenError || file.TryLockError || file.LengthError ||
    Io.File.ReadPositionalError || file.SyncError || file.WriteError || Io.Dir.DeleteFileError;
/// Everything `init` can return. Never `TornWrite` or `Unwritten`: those become
/// `RecoveryRequired` or a rewrite.
pub const InitError = LogError || reader.OpenError || error{RecoveryRequired};
pub const AppendError = error{ Failed, PayloadTooLarge, InvalidFrame, LsnExhausted } ||
    segment.LimitError || segment.CreateError || file.WriteError || file.SyncError;
pub const SyncError = error{Failed} || file.SyncError;
/// `commit`: `Failed` when the writer is latched, the leader's sync error for its batch,
/// `Canceled` (part of `file.SyncError`) when the wait or the window was canceled.
pub const CommitError = group_commit.Error;
pub const Stats = group_commit.Stats;

/// What `Writer.zero_ahead` knows of the space behind the log. Nothing depends on it but when the
/// next zeros are written.
const Room = struct {
    /// The offset where the last zeros end.
    end: u64,
    /// The syncs since the log was at `since`, and the `durable_lsn` after the last one of them.
    syncs: u32,
    since: Lsn,
    durable: Lsn,
};

const Opened = struct { current: segment.Segment, offset: u64, live_count: u32 };

/// `count` segments with contiguous indices, up to `newest`, which starts at `newest_lsn`.
pub const Live = struct { newest: u32, newest_lsn: Lsn, count: u32 };

fn options_check(options: Options) void {
    assert(options.segments_max >= 1);
    assert(options.segment_bytes_max > segment.segment_header_size);
    assert(options.segment_bytes_max <= segment.segment_bytes_limit - frame.frame_bytes_max);
    assert(options.group_commit_bytes_max >= frame.frame_bytes_max);
    assert(options.group_commit_window.nanoseconds >= 0);
    assert(options.start_lsn >= frame.lsn_first);
    assert(options.start_lsn < frame.lsn_limit);
}

fn segment_options(options: Options) segment.Options {
    options_check(options);
    return .{
        .segments_max = options.segments_max,
        .sync_policy = options.sync_policy,
        .tail_rule = options.tail_rule,
    };
}

/// Creates a segment and makes its name durable (section 2: the directory sync comes before
/// the first frame). On error nothing stays open; the file may remain, whole or not.
fn create_segment(
    io: Io,
    dir: Io.Dir,
    index: u32,
    first_lsn: Lsn,
    options: Options,
) (segment.CreateError || file.SyncError)!segment.Segment {
    assert(index >= 1);
    assert(first_lsn >= frame.lsn_first);
    const seg = try segment.Segment.create(io, dir, index, first_lsn, segment_options(options));
    errdefer seg.close(io);

    if (options.sync_policy != .none) try platform.sync_dir(io, dir);
    return seg;
}

/// Deletes the newest segment `index`, which the reader found unreadable, if it is `Unwritten`
/// (no frame was ever written to it). A partial header is `RecoveryRequired`.
fn discard_unwritten(io: Io, dir: Io.Dir, index: u32, options: segment.Options) InitError!void {
    assert(index >= 1);
    assert(options.segments_max >= 1);
    if (segment.Segment.open(io, dir, index, options)) |seg| {
        seg.close(io);
        return error.Corrupted; // It was unreadable a moment ago: it changed under us.
    } else |err| switch (err) {
        error.Unwritten => {},
        error.TornWrite => return error.RecoveryRequired,
        else => |other| return other,
    }
    var name: [segment.name_size]u8 = @splat(0);
    segment.format_name(index, &name);
    try dir.deleteFile(io, &name);
    // As in `discard_next`: the log may go on in the segment before this one.
    if (options.sync_policy != .none) try platform.sync_dir(io, dir);
}

/// The newest segment, ready to append to: opened where the reader stopped, or (re)created when
/// the log is empty or its newest segment was `Unwritten`.
fn open_tail(io: Io, dir: Io.Dir, tail: tail_mod.Tail, options: Options) InitError!Opened {
    assert(tail.live_count <= tail.file_count);
    const seg_options = segment_options(options);
    if (tail.file_count == 0) { // An empty directory: segment 1 at the first LSN.
        const created = try create_segment(io, dir, 1, options.start_lsn, options);
        return .{ .current = created, .offset = segment.segment_header_size, .live_count = 1 };
    }
    if (tail.live_count < tail.file_count) { // The newest segment was being created.
        try discard_unwritten(io, dir, tail.newest_index, seg_options);
        const offset = segment.segment_header_size;
        // One without a frame, which only a repair leaves behind, is as good as a new one, and
        // no two segments may start at the same LSN.
        if (tail.live_count == 0 or tail.position.offset > offset) {
            const first_lsn = if (tail.live_count == 0) options.start_lsn else tail.position.lsn;
            const created = try create_segment(io, dir, tail.newest_index, first_lsn, options);
            return .{ .current = created, .offset = offset, .live_count = tail.file_count };
        }
    }
    const seg = segment.Segment.open(io, dir, tail.position.segment_index, seg_options) catch |err|
        switch (err) {
            // Its header was whole when the reader looked: a change since is damage.
            error.Unwritten, error.TornWrite => return error.Corrupted,
            else => |other| return other,
        };
    errdefer seg.close(io);

    const length = try seg.length(io);
    if (length < tail.position.offset) return error.Corrupted; // Shorter than the frames read.
    const frame_bytes = tail.position.offset - segment.segment_header_size;
    if (seg.first_lsn + frame_bytes != tail.position.lsn) return error.Corrupted;
    return .{ .current = seg, .offset = tail.position.offset, .live_count = tail.live_count };
}

/// Appender over one log directory; see the file header.
pub const Writer = struct {
    dir: Io.Dir,
    options: Options,
    /// One frame's image, `frame_bytes_max` bytes, allocated at `init`.
    buf: []u8,
    current: segment.Segment,
    /// Live segments, the current one included.
    live_count: u32,
    /// Held while `current` and `live_count` change, for whoever deletes segments meanwhile.
    names: Io.Mutex,
    /// Where the next frame is written in `current`.
    offset: u64,
    /// LSN of the next frame.
    next_lsn: Lsn,
    /// LSN of the last frame appended, or 0. Whoever commits reads it while others append, so
    /// it changes only once the frame is written, and atomically.
    last_lsn: Lsn,
    /// The last frame appended was a `commit` or `checkpoint` frame; see `sync_before`.
    after_commit_point: bool,
    /// LSN of the last frame known durable, or 0; never above `last_lsn`. Changed atomically by
    /// whoever has the leadership of `group`. Another thread reads it with `durable`.
    durable_lsn: Lsn,
    /// The `durable_lsn` in the last `synced` frame that this writer has written, or 0.
    settled_lsn: Lsn,
    /// A sync failed; changed like `durable_lsn`.
    failed: bool,
    /// `start_segment` was called after that, and the caller writes what it needs once more:
    /// frames are taken and synced, but `durable_lsn` stays and nobody else can commit.
    repairing: bool,
    room: Room,
    /// Leader/follower state of `commit`.
    group: group_commit.Group,
    stats: Stats,

    /// Finds the end of the log in `dir` (opened with iteration) and takes its newest segment,
    /// creating segment 1 in an empty directory. `RecoveryRequired` for a torn tail;
    /// `WouldBlock` when another handle holds a segment; `SegmentLimit`, `Corrupted`,
    /// `ChecksumMismatch` and I/O errors from the reader, and the sync error when the tail of a
    /// non-empty log cannot be made durable (not retried, section 9). On error nothing stays
    /// open or allocated. Preconditions: `options` is coherent (`segments_max >= 1`,
    /// `segment_bytes_max` above the segment header and at most
    /// `segment_bytes_limit - frame_bytes_max`).
    pub fn init(
        target: *Writer,
        io: Io,
        gpa: Allocator,
        dir: Io.Dir,
        options: Options,
    ) InitError!void {
        options_check(options);
        assert(frame.frame_bytes_max >= frame.frame_header_size);
        const buf = try gpa.alloc(u8, frame.frame_bytes_max);
        errdefer gpa.free(buf);

        const tail = try tail_mod.find(io, gpa, dir, segment_options(options));
        if (tail.is_torn) return error.RecoveryRequired;
        // Frames read back may never have reached the disk: the last process may have been killed
        // between the write and the sync, or its sync may have failed. Before a new segment is
        // made, because that says of the one before that it is durable.
        try tail_mod.make_durable(io, dir, tail, buf, segment_options(options));
        const opened = try open_tail(io, dir, tail, options);
        errdefer opened.current.close(io);

        const frame_bytes = opened.offset - segment.segment_header_size;
        const next_lsn = opened.current.first_lsn + frame_bytes;
        target.* = .{
            .dir = dir,
            .options = options,
            .buf = buf,
            .current = opened.current,
            .live_count = opened.live_count,
            .names = .init,
            .offset = opened.offset,
            .next_lsn = next_lsn,
            .last_lsn = tail.last_lsn,
            .after_commit_point = false, // Whatever the last frame is, it was just synced.
            .durable_lsn = tail.last_lsn,
            .settled_lsn = 0,
            .failed = false,
            .repairing = false,
            .room = .{ .end = 0, .syncs = 0, .since = next_lsn, .durable = tail.last_lsn },
            .group = .{},
            .stats = .{},
        };
        target.check_invariants();
    }

    /// Closes the current segment (without a sync) and frees the buffer; `gpa` must be the
    /// allocator given to `init`. The writer is invalid afterwards.
    pub fn deinit(self: *Writer, io: Io, gpa: Allocator) void {
        assert(self.buf.len == frame.frame_bytes_max);
        assert(self.live_count >= 1);
        self.current.close(io);
        gpa.free(self.buf);
        self.* = undefined;
    }

    /// Index of the oldest live segment: the live ones are contiguous up to the current one.
    pub fn oldest_index(self: *const Writer) u32 {
        assert(self.live_count >= 1);
        // Contiguous: rotation adds `index + 1` and reclaim removes a prefix, never a middle one.
        assert(self.current.index >= self.live_count); // Indices start at 1.
        return self.current.index - (self.live_count - 1);
    }

    /// The live segments as they are now. For any thread; another one may follow at any time.
    pub fn live(self: *Writer, io: Io) Live {
        self.names.lockUncancelable(io);
        defer self.names.unlock(io);

        const newest = &self.current;
        assert(newest.index >= self.live_count);
        const first_lsn = newest.first_lsn;
        return .{ .newest = newest.index, .newest_lsn = first_lsn, .count = self.live_count };
    }

    /// Records that a reclaim deleted the `count` oldest live segments, never the current one, so
    /// a later rotation may reuse their slots under `segments_max`. For any thread.
    pub fn segments_reclaimed(self: *Writer, io: Io, count: u32) void {
        assert(count >= 1);
        self.names.lockUncancelable(io);
        assert(count < self.live_count);
        self.live_count -= count;
        self.names.unlock(io);
    }

    /// Where the next frame goes; see `Position`.
    pub fn position(self: *const Writer) Position {
        assert(self.offset >= segment.segment_header_size);
        assert(self.next_lsn >= frame.lsn_first);
        return .{
            .segment_index = self.current.index,
            .offset = self.offset,
            .lsn = self.next_lsn,
        };
    }

    /// Writes one frame at the end of the log and returns its LSN. The frame is written, not
    /// durable: `sync` makes it so. `PayloadTooLarge` (over `payload_bytes_max`), `InvalidFrame`
    /// (a payload or type ADR-0003 section 6 forbids), `LsnExhausted` (the frame would end at
    /// `2^63`), `SegmentLimit`, `SegmentIndexExhausted` and an error of the write leave the
    /// writer as it was. `Failed` means that a sync has failed.
    pub fn append(
        self: *Writer,
        io: Io,
        frame_type: frame.Type,
        payload: []const u8,
    ) AppendError!Lsn {
        assert(self.buf.len == frame.frame_bytes_max);
        assert(self.next_lsn < frame.lsn_limit);
        const parts = [_][]const u8{payload};
        return self.append_parts(io, frame_type, &parts);
    }

    /// `append` of the concatenation of `parts`, without the caller building it: the parts are
    /// copied once, straight into the frame buffer (a 1 MiB chain of page images is never
    /// copied into an intermediate payload). Same results, errors and effects as `append` of
    /// `std.mem.concat(parts)`: no parts, or only empty ones, is the empty payload, and the sum
    /// of the part lengths over `payload_bytes_max` is `PayloadTooLarge`. The parts must not
    /// alias the writer's buffer. A rejected call may overwrite the buffer's scratch bytes but
    /// leaves the log and the writer's counters unchanged.
    pub fn append_parts(
        self: *Writer,
        io: Io,
        frame_type: frame.Type,
        parts: []const []const u8,
    ) AppendError!Lsn {
        assert(self.next_lsn < frame.lsn_limit);
        const lsn = try self.append_frame(io, frame_type, parts, .settle);
        assert(lsn == self.last_lsn);
        return lsn;
    }

    /// `append_parts` for a frame that has its own LSN in it. The caller has called `settle` just
    /// before and taken `next_lsn`, and there it goes, though a sync of somebody else may have
    /// ended since. The next frame tells of that one.
    pub fn append_parts_settled(
        self: *Writer,
        io: Io,
        frame_type: frame.Type,
        parts: []const []const u8,
    ) AppendError!Lsn {
        const expected = self.next_lsn;
        const lsn = try self.append_frame(io, frame_type, parts, .is_settled);
        assert(lsn == expected);
        assert(lsn == self.last_lsn);
        return lsn;
    }

    fn append_frame(
        self: *Writer,
        io: Io,
        frame_type: frame.Type,
        parts: []const []const u8,
        settling: enum { settle, is_settled },
    ) AppendError!Lsn {
        assert(self.buf.len == frame.frame_bytes_max);
        assert(self.next_lsn < frame.lsn_limit);
        if (self.is_stuck()) return error.Failed;
        var length: u64 = 0;
        for (parts) |part| {
            length += part.len;
            if (length > frame.payload_bytes_max) return error.PayloadTooLarge;
        }
        const payload_len: u32 = @intCast(length);
        const total = frame.frame_header_size + payload_len;
        var gathered: u32 = 0;
        for (parts) |part| {
            @memcpy(self.buf[frame.frame_header_size + gathered ..][0..part.len], part);
            gathered += @intCast(part.len);
        }
        assert(gathered == payload_len);
        const payload = self.buf[frame.frame_header_size..total];
        if (!frame.payload_valid(@backingInt(frame_type), self.next_lsn, payload)) {
            return error.InvalidFrame;
        }
        const more: u32 =
            if (settling == .is_settled or self.is_settled()) 0 else frame.synced_size;
        if (self.next_lsn + total + more >= frame.lsn_limit) return error.LsnExhausted;
        const full = self.offset + total + more > self.options.segment_bytes_max;
        if (full and self.offset > segment.segment_header_size) try self.rotate(io);
        try self.sync_before(io, frame_type);
        if (settling == .settle) try self.settle(io); // Writes nothing after a rotation.

        const lsn = self.next_lsn;
        const used = frame.seal(self.buf, lsn, frame_type, payload_len);
        assert(used == total);
        try self.write_frame(io, self.buf[0..used]);
        self.after_commit_point = frame_type == .commit or frame_type == .checkpoint;
        return lsn;
    }

    /// Writes the encoded frame `image` at the end of the current segment.
    fn write_frame(self: *Writer, io: Io, image: []const u8) file.WriteError!void {
        assert(image.len >= frame.frame_header_size);
        assert(image.len <= frame.frame_bytes_max);
        try self.zero_ahead(io, self.offset + image.len);
        try self.current.append(io, image, self.offset);
        const lsn = self.next_lsn;
        self.offset += image.len;
        @atomicStore(Lsn, &self.next_lsn, lsn + image.len, .monotonic);
        @atomicStore(Lsn, &self.last_lsn, lsn, .release); // Last: it says that the frame is there.
    }

    /// Before the frame that ends at offset `end` is written: puts `Options.zeros_ahead` zeros
    /// behind it, if none are left and the last syncs were small. A sync of a file that has grown
    /// has its length to write too, and where the new blocks are, which takes a filesystem with a
    /// journal several times as long as the frames themselves. With large syncs that matters less
    /// than to write everything twice.
    ///
    /// A disk without room for them is no error here: they are taken away again for the frame.
    fn zero_ahead(self: *Writer, io: Io, end: u64) Io.Cancelable!void {
        const bytes = self.options.zeros_ahead;
        const room = &self.room;
        assert(end > self.offset);
        if (bytes == 0 or self.options.sync_policy == .none) return;
        const durable_lsn = self.durable();
        if (durable_lsn != room.durable) room.syncs += 1;
        room.durable = durable_lsn;
        if (end <= room.end) return;
        const is_worth_it = room.syncs >= self.options.zeros_after_syncs;
        if (!is_worth_it and self.next_lsn - room.since < bytes) return; // Too early to tell.
        room.* = .{ .end = 0, .syncs = 0, .since = self.next_lsn, .durable = durable_lsn };
        const to = @min(end + bytes, self.options.segment_bytes_max);
        if (!is_worth_it or to <= end) return;

        room.end = to;
        self.current.write_zeros(io, end, to) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            self.current.file.setLength(io, self.offset) catch |other| {
                if (other == error.Canceled) return error.Canceled;
            };
        };
        assert(self.room.end > self.offset);
    }

    /// The LSN of the last frame known durable, or 0. For any thread.
    pub fn durable(self: *const Writer) Lsn {
        const lsn = @atomicLoad(Lsn, &self.durable_lsn, .acquire);
        assert(lsn < frame.lsn_limit);
        return lsn;
    }

    /// True once a sync has failed, unless a repair is under way.
    fn is_stuck(self: *const Writer) bool {
        assert(self.buf.len == frame.frame_bytes_max);
        const failed = @atomicLoad(bool, &self.failed, .acquire);
        assert(failed or !self.repairing);
        return failed and !self.repairing;
    }

    /// True when the log says all that the reader has to know about the last sync.
    fn is_settled(self: *const Writer) bool {
        const durable_lsn = self.durable();
        assert(self.settled_lsn <= durable_lsn);
        assert(durable_lsn <= self.last_lsn);
        if (self.options.tail_rule != .synced_frames) return true;
        if (self.options.sync_policy == .none) return true;
        // Damage in an older segment is always reported, so only this one matters.
        return durable_lsn == self.settled_lsn or durable_lsn < self.current.first_lsn;
    }

    /// Writes the `synced` frame that the next `append` would write first, if there is one, so
    /// that the next frame starts at `next_lsn`. Errors and effects as for `append`.
    pub fn settle(self: *Writer, io: Io) AppendError!void {
        assert(self.next_lsn < frame.lsn_limit);
        if (self.is_stuck()) return error.Failed;
        if (self.is_settled()) return;
        if (self.next_lsn + frame.synced_size >= frame.lsn_limit) return error.LsnExhausted;
        const durable_lsn = self.durable(); // Another sync may end while this is written.
        const payload = frame.synced_payload(durable_lsn);
        var image: [frame.synced_size]u8 = undefined;
        const used = frame.encode(&image, self.next_lsn, .synced, &payload);
        assert(used == image.len);
        try self.write_frame(io, &image);
        self.settled_lsn = durable_lsn;
        assert(durable_lsn < self.last_lsn);
    }

    /// `TailRule.commit_frames`: a commit point (a `commit` or `checkpoint` frame) may exist on
    /// disk only when every frame before it does, and the next group only when the commit point
    /// does. A no-op for the other rule, between two frames of a group, and when nothing is
    /// pending: a caller that commits each group before it starts the next pays one sync here.
    fn sync_before(self: *Writer, io: Io, frame_type: frame.Type) SyncError!void {
        assert(self.durable() <= self.last_lsn);
        assert(self.offset >= segment.segment_header_size);
        const rule = self.options.tail_rule;
        if (rule != .commit_frames) return;
        if (!rule.proves(frame_type) and !self.after_commit_point) return;
        try self.sync(io);
        assert(self.repairing or self.durable() == self.last_lsn);
    }

    /// Makes every appended frame durable per the `SyncPolicy` and moves `durable_lsn` to the
    /// last one, only after the file sync returned. A no-op when nothing is pending. A failure
    /// leaves `durable_lsn` as it was, latches the writer and is not retried (section 9). Only for
    /// the one who appends; anyone else calls `commit`.
    pub fn sync(self: *Writer, io: Io) SyncError!void {
        assert(self.durable() <= self.last_lsn);
        assert(self.last_lsn < self.next_lsn);
        if (self.is_stuck()) return error.Failed;
        if (self.durable() == self.last_lsn) return;
        try self.group.hold(io);
        defer self.group.release(io);

        if (self.is_stuck()) return error.Failed; // By the leader that was at work.
        if (self.durable_lsn == self.last_lsn) return;
        self.stats.syncs += 1;
        try self.sync_held(io);
    }

    /// `sync` for whoever has the leadership of `group`.
    fn sync_held(self: *Writer, io: Io) SyncError!void {
        assert(self.group.leader_active);
        assert(!self.failed or self.repairing);
        self.current.sync(io) catch |err| {
            if (err != error.Canceled) self.fail(err); // That one says nothing about the disk.
            return err;
        };
        if (self.repairing) return; // Frames before it may be lost: see `end_repair`.
        @atomicStore(Lsn, &self.durable_lsn, self.last_lsn, .release);
        assert(self.durable_lsn == self.last_lsn);
    }

    /// Latches the writer. For whoever has the leadership of `group`.
    fn fail(self: *Writer, err: file.SyncError) void {
        assert(self.group.leader_active);
        self.group.batch_error = err;
        self.repairing = false;
        @atomicStore(bool, &self.failed, true, .release);
        assert(self.is_stuck());
    }

    /// Returns when `durable_lsn >= upto` (group commit). The first committer whose LSN is not
    /// durable leads: it waits `group_commit_window` unless `group_commit_bytes_max` bytes are
    /// pending, syncs once and wakes the followers, who return when their LSN is durable. A
    /// failed leader sync returns its error to the leader and every follower waiting on it,
    /// latches the writer (later calls: `Failed`) and is not retried. `upto` must be an LSN
    /// returned by `append` (or 0), so a batch always ends at or past it. Commits may overlap
    /// each other and an `append`: what is appended while the sync runs may or may not be on
    /// the disk afterwards, and counts as not. No allocation, no `io.concurrent`.
    pub fn commit(self: *Writer, io: Io, upto: Lsn) CommitError!void {
        assert(upto <= @atomicLoad(Lsn, &self.last_lsn, .acquire));
        assert(self.buf.len == frame.frame_bytes_max);
        const turn = try self.group.enter(io, &self.stats, upto, &self.durable_lsn, &self.failed);
        if (turn == .done) return;

        const pending = @atomicLoad(Lsn, &self.next_lsn, .monotonic) - self.durable();
        const window = self.options.group_commit_window;
        if (pending < self.options.group_commit_bytes_max and window.nanoseconds > 0) {
            io.sleep(window, .awake) catch |err| {
                self.group.finish(io, &self.stats, &self.durable_lsn, &self.failed, .abandoned);
                return err;
            };
        }
        const target = @atomicLoad(Lsn, &self.last_lsn, .acquire);
        assert(target >= upto);
        const outcome: group_commit.Outcome = if (self.current.sync(io)) |_|
            .{ .synced = target }
        else |err| switch (err) {
            // Canceled is not an I/O failure: nothing was learned about the disk, so the writer
            // stays usable and a waiting committer takes over as leader.
            error.Canceled => .abandoned,
            else => .{ .failed = err },
        };
        self.group.finish(io, &self.stats, &self.durable_lsn, &self.failed, outcome);
        switch (outcome) {
            .failed => |err| return err,
            .abandoned => return error.Canceled,
            .synced => {},
        }
        assert(self.durable() >= upto);
    }

    /// Section 9 rotation: sync the full segment, create the next one, then hand the lock over.
    /// The limit errors come first, before any side effect.
    fn rotate(self: *Writer, io: Io) AppendError!void {
        assert(self.offset > segment.segment_header_size);
        assert(self.next_lsn > self.current.first_lsn);
        const seg_options = segment_options(self.options);
        const index = try segment.index_next(self.current.index, self.live(io).count, seg_options);
        try self.group.hold(io); // Nobody may be syncing the segment that is left.
        defer self.group.release(io);

        if (self.is_stuck()) return error.Failed;
        try self.sync_held(io);
        try self.enter_segment(io, index);
    }

    /// Goes on in a new segment, so that all that was appended until now can be deleted once it
    /// is no longer needed (`reclaim.zig`). Does nothing if the current one holds no frame.
    ///
    /// After a failed sync it begins a repair: the caller writes everything it needs once more
    /// and ends with `Reclaim.checkpoint`. The segment with the frames that may be lost is left
    /// as it is. Until the end `append` and `sync` work, and every `commit` fails.
    pub fn start_segment(self: *Writer, io: Io) AppendError!void {
        assert(self.next_lsn >= self.current.first_lsn);
        assert(self.offset >= segment.segment_header_size);
        const is_empty = self.offset == segment.segment_header_size;
        const seg_options = segment_options(self.options);
        const next = segment.index_next(self.current.index, self.live(io).count, seg_options);
        const index = if (is_empty) self.current.index else try next;
        try self.group.hold(io);
        defer self.group.release(io);

        const failed = self.failed;
        if (!failed) try self.sync_held(io);
        if (!is_empty) try self.enter_segment(io, index);
        self.repairing = failed;
    }

    /// Ends a repair, if one is under way: the last frame is durable, and the segments from
    /// before the repair are deleted. `Reclaim.checkpoint` calls it.
    pub fn end_repair(self: *Writer, io: Io) Io.Cancelable!void {
        assert(self.last_lsn >= frame.lsn_first);
        assert(!self.is_stuck());
        if (!self.repairing) return;
        try self.group.hold(io);
        defer self.group.release(io);

        self.group.batch_error = null;
        self.repairing = false;
        @atomicStore(Lsn, &self.durable_lsn, self.last_lsn, .release);
        @atomicStore(bool, &self.failed, false, .release);
    }

    /// Creates segment `index` and moves on to it. After an error the writer is as it was, unless
    /// it was `InputOutput`: then it has failed, because the disk has.
    fn enter_segment(self: *Writer, io: Io, index: u32) AppendError!void {
        assert(self.group.leader_active);
        assert(index == self.current.index + 1);
        const next = self.create_next(io, index) catch |err| {
            if (err == error.InputOutput) self.fail(error.InputOutput);
            return err;
        };
        self.offset = segment.segment_header_size;
        self.room.end = 0;
        self.names.lockUncancelable(io);
        defer self.names.unlock(io);

        const previous = self.current;
        self.current = next;
        self.live_count += 1;
        previous.close(io); // After the new segment is locked: no gap.
        assert(self.current.first_lsn == self.next_lsn);
    }

    /// The new segment `index`. After an error none of it is left, or else the writer has failed:
    /// a reader takes a newer segment, whole or not, for the proof that the current one was
    /// synced to its end, which it is not once the writer has gone on in it.
    fn create_next(
        self: *Writer,
        io: Io,
        index: u32,
    ) (segment.CreateError || file.SyncError)!segment.Segment {
        assert(index > self.current.index);
        assert(self.next_lsn > self.current.first_lsn);
        if (create_segment(io, self.dir, index, self.next_lsn, self.options)) |created| {
            return created;
        } else |err| {
            if (err == error.InputOutput) return err; // The caller latches the writer.
            self.discard_next(io, index) catch {
                self.fail(error.InputOutput);
                return err;
            };
            // Only what a writer that had failed could not delete can have been in the way: nobody
            // else creates segments while this one has the newest one locked.
            if (err != error.PathAlreadyExists) return err;
        }
        return create_segment(io, self.dir, index, self.next_lsn, self.options);
    }

    /// Deletes the file of segment `index`, if there is one, for good.
    fn discard_next(
        self: *Writer,
        io: Io,
        index: u32,
    ) (Io.Dir.DeleteFileError || file.SyncError)!void {
        assert(self.group.leader_active);
        assert(index > self.current.index);
        var name: [segment.name_size]u8 = @splat(0);
        segment.format_name(index, &name);
        self.dir.deleteFile(io, &name) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |other| return other,
        };
        if (self.options.sync_policy != .none) try platform.sync_dir(io, self.dir);
    }

    /// Asserts internal consistency: counters, buffer and the LSN identity of section 5.
    pub fn check_invariants(self: *const Writer) void {
        assert(self.buf.len == frame.frame_bytes_max);
        assert(self.live_count >= 1);
        assert(self.live_count <= self.options.segments_max);
        assert(self.offset >= segment.segment_header_size);
        // No upper bound on `offset`: a log reopened with a smaller `segment_bytes_max` than its
        // newest segment is not an error, `append` rotates before the next frame.
        assert(self.offset <= segment.segment_bytes_limit);
        assert(self.next_lsn >= frame.lsn_first);
        assert(self.next_lsn < frame.lsn_limit);
        const frame_bytes = self.offset - segment.segment_header_size;
        assert(self.next_lsn == self.current.first_lsn + frame_bytes);
        assert(self.settled_lsn <= self.durable_lsn);
        assert(self.durable_lsn <= self.last_lsn);
        assert(self.last_lsn < self.next_lsn);
        if (self.last_lsn == 0) assert(self.durable_lsn == 0);
    }
};

test {
    // Contract tests live in their own files (800-line limit).
    _ = @import("writer_test.zig");
    _ = @import("writer_tail_test.zig");
    _ = @import("writer_fault_test.zig");
    _ = @import("writer_commit_test.zig");
    _ = @import("writer_parts_test.zig");
    _ = @import("writer_zeros_test.zig");
    _ = @import("tail_rule_test.zig");
    _ = @import("group_commit.zig");
}
