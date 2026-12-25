//! Tests for `segment.TailRule` (ADR-0003 section 8): what the writer makes durable before a
//! commit point, and what the reader makes of a damaged frame with intact ones after it. Logs
//! are written by the real `Writer` on a tmpDir and damaged through the plain `Io`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("../testing/fault_io.zig");
const frame = @import("frame.zig");
const reader = @import("reader.zig");
const segment = @import("segment.zig");
const writer_mod = @import("writer.zig");

const FaultIo = fault_io.FaultIo;
const TailRule = segment.TailRule;
const Writer = writer_mod.Writer;

const io = testing.io;
const gpa = testing.allocator;
const record_len: u32 = 100;
const record: [record_len]u8 = @splat(0xa5);

fn options(rule: TailRule, segment_bytes_max: u64) writer_mod.Options {
    assert(segment_bytes_max > segment.segment_header_size);
    assert(segment_bytes_max <= 1 << 20);
    return .{
        .segments_max = 8,
        .sync_policy = .fsync,
        .tail_rule = rule,
        .segment_bytes_max = segment_bytes_max,
    };
}

fn append_commit(w: *Writer, over: Io, first_lsn: frame.Lsn) !frame.Lsn {
    assert(first_lsn >= frame.lsn_first);
    assert(first_lsn < w.next_lsn);
    const payload = frame.commit_payload(first_lsn);
    return w.append(over, .commit, &payload);
}

/// Flips one byte of segment 1 at the start of the payload of the frame at `lsn`.
fn damage(dir: Io.Dir, lsn: frame.Lsn) !void {
    assert(lsn >= frame.lsn_first);
    assert(frame.frame_header_size < frame.commit_point_size);
    try flip(dir, lsn, frame.frame_header_size);
}

/// Flips byte `index` of the frame at `lsn` in segment 1; a second call undoes it.
fn flip(dir: Io.Dir, lsn: frame.Lsn, index: u32) !void {
    assert(lsn >= frame.lsn_first);
    assert(index < frame.frame_bytes_max);
    const file = try dir.openFile(io, "wal-00000001.log", .{ .mode = .read_write });
    defer file.close(io);

    const at = segment.segment_header_size + (lsn - frame.lsn_first) + index;
    var byte: [1]u8 = undefined;
    assert(try file.readPositionalAll(io, &byte, at) == 1);
    byte[0] ^= 0xff;
    try file.writePositionalAll(io, &byte, at);
}

/// Reads the whole log in `dir`; returns the frames read before its end, or its error.
fn read_all(dir: Io.Dir, rule: TailRule) !u32 {
    assert(record_len >= 1);
    var rd: reader.Reader = undefined;
    try reader.Reader.open(&rd, io, gpa, dir, .{
        .segments_max = 8,
        .sync_policy = .none,
        .tail_rule = rule,
    });
    defer rd.deinit(io, gpa);

    var frames: u32 = 0;
    assert(rd.live_count >= 1);
    for (0..64) |_| {
        if (try rd.next(io) == null) return frames;
        frames += 1;
    }
    return error.TestUnexpectedResult;
}

/// Two records, then a commit frame when `committed`; returns the LSNs of the frames.
fn write_group(dir: Io.Dir, committed: bool) ![3]frame.Lsn {
    var w: Writer = undefined;
    try Writer.init(&w, io, gpa, dir, options(.commit_frames, 1 << 20));
    defer w.deinit(io, gpa);

    const first = try w.append(io, .record, &record);
    const second = try w.append(io, .record, &record);
    assert(second > first);
    assert(w.last_lsn == second);
    const last = if (committed) try append_commit(&w, io, first) else 0;
    try w.sync(io);
    return .{ first, second, last };
}

test "tail rule: only a commit point proves the frames before it durable" {
    try testing.expect(TailRule.commit_frames.proves(.commit));
    try testing.expect(TailRule.commit_frames.proves(.checkpoint));
    for ([_]frame.Type{ .record, .page_image, .page_images, @fromBackingInt(200) }) |other| {
        try testing.expect(!TailRule.commit_frames.proves(other));
        try testing.expect(TailRule.every_frame.proves(other));
    }
}

test "tail rule: the writer syncs what is pending before a commit point, and only then" {
    for ([_]TailRule{ .commit_frames, .every_frame }) |rule| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var fio: FaultIo = undefined;
        FaultIo.init(&fio, io, .{ .write = .none, .read = .none, .after_calls = 0 });
        var w: Writer = undefined;
        try Writer.init(&w, fio.io(), gpa, tmp.dir, options(rule, 1 << 20));
        defer w.deinit(io, gpa);

        const opened = fio.sync_calls;
        const first = try w.append(fio.io(), .record, &record);
        const second = try w.append(fio.io(), .record, &record);
        try testing.expectEqual(opened, fio.sync_calls); // Records alone sync nothing.

        const last = try append_commit(&w, fio.io(), first);
        const extra: u32 = if (rule == .commit_frames) 1 else 0;
        try testing.expectEqual(opened + extra, fio.sync_calls);
        try testing.expectEqual(if (extra == 1) second else 0, w.durable_lsn);
        try w.commit(fio.io(), last);
        try testing.expectEqual(opened + extra + 1, fio.sync_calls);
        try testing.expectEqual(last, w.durable_lsn);
    }
}

test "tail rule: the writer syncs a pending commit point before the next frame" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var fio: FaultIo = undefined;
    FaultIo.init(&fio, io, .{ .write = .none, .read = .none, .after_calls = 0 });
    var w: Writer = undefined;
    try Writer.init(&w, fio.io(), gpa, tmp.dir, options(.commit_frames, 1 << 20));
    defer w.deinit(io, gpa);

    const first = try w.append(fio.io(), .record, &record);
    const last = try append_commit(&w, fio.io(), first); // Not committed by the caller.
    const before = fio.sync_calls;
    const second = try w.append(fio.io(), .record, &record);
    try testing.expectEqual(before + 1, fio.sync_calls);
    try testing.expectEqual(last, w.durable_lsn);
    _ = try w.append(fio.io(), .record, &record); // Inside the group: nothing to sync.
    try testing.expectEqual(before + 1, fio.sync_calls);

    // A commit point that the caller has committed costs nothing here.
    try w.commit(fio.io(), try append_commit(&w, fio.io(), second));
    const committed = fio.sync_calls;
    _ = try w.append(fio.io(), .record, &record);
    try testing.expectEqual(committed, fio.sync_calls);
}

test "tail rule: a rotation before a commit point is sync enough" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var fio: FaultIo = undefined;
    FaultIo.init(&fio, io, .{ .write = .none, .read = .none, .after_calls = 0 });
    var w: Writer = undefined;
    // Room for one record and not for the commit frame after it.
    const room = segment.segment_header_size + frame.frame_header_size + record_len;
    try Writer.init(&w, fio.io(), gpa, tmp.dir, options(.commit_frames, room + 1));
    defer w.deinit(io, gpa);

    const first = try w.append(fio.io(), .record, &record);
    const before = fio.sync_calls;
    _ = try append_commit(&w, fio.io(), first);
    try testing.expectEqual(before + 3, fio.sync_calls); // Old segment, new one, directory.
    try testing.expectEqual(@as(u32, 2), w.live_count);
    try testing.expectEqual(first, w.durable_lsn);
}

test "tail rule: a failed sync before a commit point writes no commit frame" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var fio: FaultIo = undefined;
    FaultIo.init(&fio, io, .{ .write = .none, .read = .none, .after_calls = 0 });
    var w: Writer = undefined;
    try Writer.init(&w, fio.io(), gpa, tmp.dir, options(.commit_frames, 1 << 20));
    defer w.deinit(io, gpa);

    const first = try w.append(fio.io(), .record, &record);
    fio.plan.sync_fail_after = fio.sync_calls;
    const writes = fio.write_calls;
    try testing.expectError(error.InputOutput, append_commit(&w, fio.io(), first));
    try testing.expectEqual(writes, fio.write_calls);
    try testing.expectEqual(first, w.last_lsn);
    try testing.expectError(error.Failed, w.append(fio.io(), .record, &record));
}

test "tail rule: a damaged frame of a group without its commit frame is a torn tail" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const lsns = try write_group(tmp.dir, false);
    try damage(tmp.dir, lsns[0]); // The record after it is intact.

    try testing.expectError(error.TornWrite, read_all(tmp.dir, .commit_frames));
    try testing.expectError(error.ChecksumMismatch, read_all(tmp.dir, .every_frame));
}

test "tail rule: a damaged frame of a group with its commit frame is reported" {
    for (0..2) |damaged| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const lsns = try write_group(tmp.dir, true);
        try testing.expectEqual(@as(u32, 3), try read_all(tmp.dir, .commit_frames));
        try damage(tmp.dir, lsns[damaged]);
        try testing.expectError(error.ChecksumMismatch, read_all(tmp.dir, .commit_frames));
        try testing.expectError(error.ChecksumMismatch, read_all(tmp.dir, .every_frame));
    }
}

test "tail rule: a damaged commit frame with the next group behind it is reported" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const lsns = try write_group(tmp.dir, true);
    const alone = lsns[2];
    for (0..frame.commit_point_size) |index| { // Nothing behind it: a torn tail, a known limit.
        try flip(tmp.dir, alone, @intCast(index));
        try testing.expectError(error.TornWrite, read_all(tmp.dir, .commit_frames));
        try flip(tmp.dir, alone, @intCast(index));
    }

    const next = try write_group(tmp.dir, false); // Killed before its commit frame.
    try testing.expectEqual(alone + frame.commit_point_size, next[0]);
    try testing.expectEqual(@as(u32, 5), try read_all(tmp.dir, .commit_frames));
    for (0..frame.commit_point_size) |index| {
        try flip(tmp.dir, alone, @intCast(index));
        if (read_all(tmp.dir, .commit_frames)) |_| {
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.ChecksumMismatch, error.Corrupted => {},
            else => return err,
        }
        try flip(tmp.dir, alone, @intCast(index));
    }
}

test "tail rule: a lost record as long as a commit frame is still a torn tail" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = undefined;
    try Writer.init(&w, io, gpa, tmp.dir, options(.commit_frames, 1 << 20));
    const short: [8]u8 = @splat(0xa5);
    const first = try w.append(io, .record, &short);
    const second = try w.append(io, .record, &record);
    w.deinit(io, gpa);
    assert(second == first + frame.commit_point_size);

    // The second record reached the disk and the sector of the first one did not: it holds what
    // was there before, zeros or the bytes of some other file, even an older commit frame.
    var stale: [frame.commit_point_size]u8 = undefined;
    const used = frame.encode(&stale, 1 << 20, .commit, &frame.commit_payload(1));
    assert(used == stale.len);
    std.mem.writeInt(u32, stale[0..4], 9, .little); // Cut from a frame at another offset.
    for ([_][frame.commit_point_size]u8{ @splat(0), stale }) |left| {
        const file = try tmp.dir.openFile(io, "wal-00000001.log", .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, &left, segment.segment_header_size);
        try testing.expectError(error.TornWrite, read_all(tmp.dir, .commit_frames));
    }
}
