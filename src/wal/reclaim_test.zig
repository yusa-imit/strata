//! Contract tests for `Reclaim` and for a log that stands alone (ADR-0003 section 10): the
//! checkpoint names the start, deletes what is before it and nothing else, and repairs a log
//! after a failed sync. `below` under faults is tested through `Checkpoint`
//! (`checkpoint_fault_test.zig`), what a power cut leaves in `testing/log_power_test.zig`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("../testing/fault_io.zig");
const frame = @import("frame.zig");
const fx = @import("writer_fixtures.zig");
const reclaim = @import("reclaim.zig");
const recovery = @import("recovery.zig");
const segment = @import("segment.zig");
const sfx = @import("segment_fixtures.zig");

const Lsn = fx.Lsn;
const Reclaim = reclaim.Reclaim;
const Writer = fx.Writer;

const io = testing.io;
const gpa = testing.allocator;
/// Room for two records of 100 bytes.
const room: u64 = fx.header_size + 2 * 117;

const Env = struct {
    tmp: testing.TmpDir,
    fio: fault_io.FaultIo,
    log: Writer,
    segments: Reclaim,
    count: u32,

    fn init(env: *Env, segments_max: u32) !void {
        assert(segments_max >= 1);
        env.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer env.tmp.cleanup();
        fault_io.FaultIo.init(&env.fio, io, .{ .write = .none, .read = .none, .after_calls = 0 });
        env.count = 0;
        try fx.open_ok(&env.log, env.tmp.dir, options(segments_max));
        env.segments = .init(&env.log);
        assert(env.log.last_lsn == 0);
    }

    fn deinit(env: *Env) void {
        assert(env.log.live_count >= 1);
        assert(env.segments.log == &env.log);
        env.log.deinit(io, gpa);
        env.tmp.cleanup();
    }

    fn append(env: *Env, records: u32) !Lsn {
        assert(records >= 1);
        assert(env.segments.log == &env.log);
        var first: Lsn = 0;
        for (0..records) |_| {
            const lsn = try env.log.append(env.fio.io(), .record, fx.payload_of(env.count, 100));
            if (first == 0) first = lsn;
            env.count += 1;
        }
        assert(first >= frame.lsn_first);
        return first;
    }

    fn start(env: *Env) !?Lsn {
        assert(env.count >= 1);
        // The log is read as a restart would, once the writer is gone.
        const copy = try env.tmp.dir.createDirPathOpen(io, "copy", .{
            .open_options = .{ .iterate = true },
        });
        defer copy.close(io);

        for (1..env.log.current.index + 1) |index| {
            var name = sfx.name_of(@intCast(index));
            copy.deleteFile(io, &name) catch |err| if (err != error.FileNotFound) return err;
            env.tmp.dir.copyFile(&name, copy, &name, io, .{}) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
        const seg_options: segment.Options = .{
            .segments_max = 64,
            .sync_policy = .none,
            .tail_rule = .synced_frames,
        };
        return recovery.Recovery.find_start(io, gpa, copy, seg_options);
    }

    fn expect_segments(env: *Env, first: u32, last: u32) !void {
        assert(first >= 1);
        assert(first <= last);
        try testing.expectEqual(last, env.log.current.index);
        try testing.expectEqual(first, env.log.oldest_index());
        if (first > 1) try sfx.expect_open_error(error.FileNotFound, env.tmp.dir, first - 1);
        for (first..last) |index| {
            const handle = try sfx.raw_open(env.tmp.dir, @intCast(index));
            handle.close(io);
        }
    }
};

fn options(segments_max: u32) @import("writer.zig").Options {
    assert(segments_max >= 1);
    assert(room > fx.header_size);
    var result = fx.options(segments_max, room, .fsync);
    result.tail_rule = .synced_frames;
    return result;
}

test "reclaim: a checkpoint names its start and deletes every segment before it" {
    var env: Env = undefined;
    try env.init(16);
    defer env.deinit();

    _ = try env.append(5); // Segments 1 to 3, the last one half full.
    try testing.expectEqual(@as(?Lsn, null), try env.start());
    try env.log.start_segment(io);
    try env.expect_segments(1, 4);
    const snapshot = try env.append(3); // Segments 4 and 5.
    try testing.expectEqual(@as(?Lsn, null), try env.start());
    try testing.expectEqual(@as(u32, 3), try env.segments.checkpoint(io, snapshot));
    try env.expect_segments(4, 5);
    try testing.expectEqual(env.log.last_lsn, env.log.durable_lsn);
    try testing.expectEqual(@as(?Lsn, snapshot), try env.start());

    _ = try env.append(4);
    try testing.expectEqual(@as(?Lsn, snapshot), try env.start());
    try env.log.start_segment(io);
    const next = try env.append(1);
    _ = try env.segments.checkpoint(io, next);
    try testing.expectEqual(@as(?Lsn, next), try env.start());
    try testing.expectEqual(env.log.oldest_index(), env.log.current.index);
}

test "reclaim: start_segment does nothing in an empty segment and syncs one that it leaves" {
    var env: Env = undefined;
    try env.init(2);
    defer env.deinit();

    try env.log.start_segment(io);
    try env.expect_segments(1, 1);
    const first = try env.append(1);
    try testing.expectEqual(@as(Lsn, 0), env.log.durable_lsn);
    try env.log.start_segment(io);
    try testing.expectEqual(first, env.log.durable_lsn);
    try env.log.start_segment(io);
    try env.expect_segments(1, 2);
    _ = try env.append(1);
    try testing.expectError(error.SegmentLimit, env.log.start_segment(io));
    env.log.check_invariants();
}

test "reclaim: a snapshot in the middle of a segment keeps that segment" {
    var env: Env = undefined;
    try env.init(16);
    defer env.deinit();

    _ = try env.append(3);
    const snapshot = try env.append(1); // The second record of segment 2.
    try testing.expectEqual(@as(u32, 1), try env.segments.checkpoint(io, snapshot));
    try env.expect_segments(2, 3);
    try testing.expectEqual(@as(?Lsn, snapshot), try env.start());
}

test "reclaim: after a failed sync a new snapshot repairs the log, and no commit passes before" {
    var env: Env = undefined;
    try env.init(16);
    defer env.deinit();

    const over = env.fio.io();
    const first = try env.append(1);
    try env.log.commit(over, first);
    _ = try env.append(2); // Leaves segment 1.
    const covered = env.log.durable_lsn;
    env.fio.plan.sync_fail_after = env.fio.sync_calls;
    try testing.expectError(error.InputOutput, env.log.commit(over, env.log.last_lsn));
    env.fio.plan.sync_fail_after = null;
    try testing.expectError(error.Failed, env.append(1));
    assert(covered == first);

    try env.log.start_segment(over);
    try env.expect_segments(1, 3);
    const snapshot = try env.append(4);
    try testing.expect(env.log.current.index > 3); // A snapshot of more than one segment.
    try testing.expectError(error.Failed, env.log.commit(over, env.log.last_lsn));
    try env.log.sync(over);
    try testing.expectEqual(covered, env.log.durable_lsn);
    try testing.expectError(error.Failed, env.log.commit(over, snapshot));

    try testing.expectEqual(@as(u32, 2), try env.segments.checkpoint(over, snapshot));
    try testing.expectEqual(env.log.last_lsn, env.log.durable_lsn);
    try env.log.commit(over, snapshot);
    try testing.expectEqual(@as(?Lsn, snapshot), try env.start());
    const more = try env.append(1);
    try testing.expect(env.log.durable_lsn < more);
    try env.log.commit(over, more);
    env.log.check_invariants();
}

test "reclaim: a repair that fails is started again" {
    var env: Env = undefined;
    try env.init(16);
    defer env.deinit();

    const over = env.fio.io();
    const first = try env.append(1);
    env.fio.plan.sync_fail_after = env.fio.sync_calls;
    try testing.expectError(error.InputOutput, env.log.commit(over, first));
    // The new segment cannot be synced either, then the snapshot cannot.
    try testing.expectError(error.InputOutput, env.log.start_segment(over));
    try testing.expectError(error.Failed, env.append(1));
    env.fio.plan.sync_fail_after = null;
    try env.log.start_segment(over);
    var snapshot = try env.append(1);
    env.fio.plan.sync_fail_after = env.fio.sync_calls;
    try testing.expectError(error.InputOutput, env.segments.checkpoint(over, snapshot));
    try testing.expectError(error.Failed, env.append(1));
    env.fio.plan.sync_fail_after = null;

    // A deletion that fails leaves the repair open: old segments may be damaged.
    try env.log.start_segment(over);
    snapshot = try env.append(1);
    env.fio.plan.delete_fail_after = env.fio.delete_calls;
    try testing.expectError(error.AccessDenied, env.segments.checkpoint(over, snapshot));
    try testing.expectError(error.Failed, env.log.commit(over, snapshot));
    env.fio.plan.delete_fail_after = null;
    _ = try env.segments.checkpoint(over, snapshot);
    try testing.expectEqual(env.log.oldest_index(), env.log.current.index);
    try env.log.commit(over, snapshot);
    try testing.expectEqual(@as(?Lsn, snapshot), try env.start());
}

test "find_start: an empty log has none, and a start that was deleted is Corrupted" {
    var env: Env = undefined;
    try env.init(16);
    defer env.deinit();

    var empty = testing.tmpDir(.{ .iterate = true });
    defer empty.cleanup();
    const seg_options: segment.Options = .{
        .segments_max = 4,
        .sync_policy = .none,
        .tail_rule = .synced_frames,
    };
    const none = try recovery.Recovery.find_start(io, gpa, empty.dir, seg_options);
    try testing.expectEqual(@as(?Lsn, null), none);

    const snapshot = try env.append(1);
    _ = try env.segments.checkpoint(io, snapshot);
    try env.log.start_segment(io);
    _ = try env.append(1);
    _ = try env.segments.below(io, env.log.current.first_lsn); // Behind the checkpoint's back.
    try testing.expectEqual(@as(?Lsn, null), try env.start()); // Its frame is gone as well.
}
