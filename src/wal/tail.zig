//! The end of a log that is there: where it is, and how far the disk is known to have it
//! (ADR-0003 section 9). For `Writer.init` and `Recovery.sync_log`.
//!
//! A sync that succeeds is no proof that the disk has every byte a reader sees. When one fails, the
//! kernel takes the pages it could not write for clean and keeps them, so a process that starts
//! afterwards reads them, and no later sync writes them. What the log says about itself is a
//! proof: the frames before a commit point under `commit_frames`, and those a `synced` frame names
//! under `synced_frames`, were durable before that frame was written. Everything after the last
//! such claim is written once more, byte for byte, and then synced.
//!
//! Allocation: the reader's buffer in `find`, freed before it returns.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const file = @import("../file/file.zig");
const platform = @import("../file/platform.zig");
const frame = @import("frame.zig");
const reader = @import("reader.zig");
const segment = @import("segment.zig");

const Lsn = frame.Lsn;

/// Frames are at least a header, so a segment holds at most this many.
const frames_per_segment_max: u64 =
    @divFloor(segment.segment_bytes_limit, frame.frame_header_size) + 1;

pub const Error = reader.OpenError || reader.FormatError || file.WriteError || file.SyncError;

/// What `find` saw. The indices are 0 where there is no such segment.
pub const Tail = struct {
    position: reader.Position,
    last_lsn: Lsn,
    file_count: u32,
    live_count: u32,
    newest_index: u32,
    /// Index of the newest segment with a readable header.
    live_index: u32,
    /// The log ends in a frame that a crash has cut.
    is_torn: bool,
    /// The first byte that the disk is not known to have: its segment, and its offset there.
    unsure_index: u32,
    unsure_offset: u64,
};

/// Reads the log to its end. The reader is closed again before this returns, so its locks are
/// released.
pub fn find(io: Io, gpa: Allocator, dir: Io.Dir, options: segment.Options) Error!Tail {
    assert(options.segments_max >= 1);
    var rd: reader.Reader = undefined;
    try reader.Reader.open(&rd, io, gpa, dir, options);
    defer rd.deinit(io, gpa);

    const frames_max = @as(u64, options.segments_max) * frames_per_segment_max;
    var last_lsn: Lsn = 0;
    var claimed: Lsn = 0;
    const is_torn = for (0..frames_max) |_| {
        const found = rd.next(io) catch |err| switch (err) {
            error.TornWrite => break true,
            else => |other| return other,
        };
        const got = found orelse break false;
        last_lsn = got.lsn;
        if (claim_of(options.tail_rule, got)) |lsn| claimed = @max(claimed, lsn);
    } else return error.Corrupted; // Unreachable for a sane log: the bound exceeds its frames.
    var tail: Tail = .{
        .position = rd.position(),
        .last_lsn = last_lsn,
        .file_count = rd.file_count,
        .live_count = rd.live_count,
        .newest_index = if (rd.file_count == 0) 0 else rd.entries[rd.file_count - 1].index,
        .live_index = if (rd.live_count == 0) 0 else rd.entries[rd.live_count - 1].index,
        .is_torn = is_torn,
        .unsure_index = 0,
        .unsure_offset = 0,
    };
    assert(tail.live_count <= tail.file_count);
    const live = rd.entries[0..rd.live_count];
    if (live.len == 0) return tail;
    // Without a claim, all of the newest segment, because the one before was synced when it was
    // made. Not so under `synced_frames`: `Writer.start_segment` leaves it unsynced in a repair.
    const from_first = options.tail_rule == .synced_frames;
    tail.unsure_index = if (from_first) live[0].index else tail.live_index;
    for (live) |entry| {
        if (entry.first_lsn > claimed) break;
        tail.unsure_index = entry.index;
        tail.unsure_offset = segment.segment_header_size + (claimed - entry.first_lsn);
    }
    return tail;
}

/// An LSN such that every frame before it was durable when `got` was written, if `got` says so.
fn claim_of(rule: segment.TailRule, got: frame.Frame) ?Lsn {
    assert(got.lsn >= frame.lsn_first);
    const lsn = switch (rule) {
        .every_frame => return null,
        .commit_frames => switch (got.frame_type) {
            .commit, .checkpoint => got.lsn,
            else => return null,
        },
        .synced_frames => switch (got.frame_type) {
            .synced => frame.synced_lsn(got.payload), // That frame is durable too, but how long?
            else => return null,
        },
    };
    assert(lsn <= got.lsn);
    return lsn;
}

/// Makes every byte up to `tail.position` durable, and the names of the segments. No segment may be
/// open; `buf` is for the caller to lend. A no-op for `SyncPolicy.none` and for an empty log.
pub fn make_durable(
    io: Io,
    dir: Io.Dir,
    tail: Tail,
    buf: []u8,
    options: segment.Options,
) Error!void {
    assert(tail.unsure_index <= tail.live_index);
    assert(buf.len >= 1);
    if (options.sync_policy == .none or tail.live_count == 0) return;
    for (tail.unsure_index..@as(u64, tail.live_index) + 1) |index| {
        // Its header was whole when the reader looked: a change since is damage.
        const opened = segment.Segment.open(io, dir, @intCast(index), options);
        const seg = opened catch |err| switch (err) {
            error.Unwritten, error.TornWrite => return error.Corrupted,
            else => |other| return other,
        };
        defer seg.close(io);

        const from = if (index == tail.unsure_index) tail.unsure_offset else 0;
        const is_last = index == tail.position.segment_index;
        const to = if (is_last) tail.position.offset else try seg.length(io);
        if (to < from) return error.Corrupted; // Shorter than the frames read.
        try write_again(io, &seg, from, to, buf);
    }
    try platform.sync_dir(io, dir);
}

/// Writes the bytes `[from, to)` of `seg` over themselves and syncs.
fn write_again(io: Io, seg: *const segment.Segment, from: u64, to: u64, buf: []u8) Error!void {
    assert(from <= to);
    assert(to <= segment.segment_bytes_limit);
    var offset = from;
    while (offset < to) {
        const chunk = buf[0..@intCast(@min(buf.len, to - offset))];
        seg.file.readAtAll(io, chunk, offset) catch |err| switch (err) {
            error.UnexpectedEof => return error.Corrupted, // Shorter than a moment ago.
            else => |other| return other,
        };
        try seg.file.writeAtAll(io, chunk, offset);
        offset += chunk.len;
    }
    try seg.sync(io);
}
