//! Contract tests for `Writer.commit` (ADR-0003 section 9, plan 004 item 6): the single
//! committer, a commit of an already durable LSN, eight concurrent committers sharing syncs, a
//! failed leader sync reaching its whole batch, the byte threshold skipping the window, no
//! allocation after `init`, and commits while another task appends. Concurrent tests assert
//! order-free facts only (`durable_lsn >= upto`, fewer syncs than commits): `std.testing.io` may
//! run the tasks one after another or in parallel. Shared helpers are in `writer_fixtures.zig`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("../testing/fault_io.zig");
const frame = @import("frame.zig");
const fx = @import("writer_fixtures.zig");
const reader = @import("reader.zig");

const group_commit = @import("group_commit.zig");
const writer_mod = @import("writer.zig");
const Writer = fx.Writer;
const Lsn = fx.Lsn;

const committers_count: usize = 8;

fn commit_options(window_ms: i64, bytes_max: u32) writer_mod.Options {
    assert(window_ms >= 0);
    assert(bytes_max >= frame.frame_bytes_max);
    var options = fx.options(4, 1 << 20, .fsync);
    options.group_commit_window = Io.Duration.fromMilliseconds(window_ms);
    options.group_commit_bytes_max = bytes_max;
    return options;
}

const Slot = struct { upto: Lsn, result: ?anyerror = null, done: bool = false };

fn commit_task(w: *Writer, io: Io, slot: *Slot) void {
    assert(slot.upto >= frame.lsn_first);
    assert(!slot.done);
    w.commit(io, slot.upto) catch |err| {
        slot.result = err;
    };
    slot.done = true;
}

/// Appends `committers_count` frames and returns the slots, one per frame LSN.
fn append_batch(w: *Writer, slots: *[committers_count]Slot) !void {
    assert(slots.len == committers_count);
    assert(w.durable_lsn == w.last_lsn);
    for (slots, 0..) |*slot, i| {
        const lsn = try fx.append_ok(w, fx.payload_of(i, 10 + i));
        slot.* = .{ .upto = lsn };
    }
    try testing.expectEqual(@as(Lsn, 0), w.durable_lsn);
}

fn run_batch(w: *Writer, io: Io, slots: *[committers_count]Slot) !void {
    assert(slots.len == committers_count);
    assert(w.last_lsn >= slots[0].upto);
    var group: Io.Group = .init;
    for (slots) |*slot| group.async(testing.io, commit_task, .{ w, io, slot });
    try group.await(testing.io);
    for (slots) |slot| try testing.expect(slot.done);
}

test "commit: one committer syncs once and returns with durable_lsn >= upto" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = undefined;
    try fx.open_ok(&w, tmp.dir, commit_options(1, frame.frame_bytes_max));
    defer w.deinit(testing.io, testing.allocator);

    assert(w.stats.syncs == 0);
    assert(w.durable_lsn == 0);
    _ = try fx.append_ok(&w, fx.pa);
    const last = try fx.append_ok(&w, fx.pb);
    try testing.expectEqual(@as(u64, 0), w.stats.syncs);
    try w.commit(testing.io, last);
    w.check_invariants();
    try testing.expectEqual(last, w.durable_lsn);
    try testing.expectEqual(@as(u64, 1), w.stats.syncs);
    try testing.expectEqual(@as(u64, 1), w.stats.commits);
}

test "commit: an LSN that is already durable returns without a sync" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = undefined;
    try fx.open_ok(&w, tmp.dir, commit_options(1, frame.frame_bytes_max));
    defer w.deinit(testing.io, testing.allocator);

    assert(w.stats.commits == 0);
    assert(!w.failed);
    const first = try fx.append_ok(&w, fx.pa);
    const second = try fx.append_ok(&w, fx.pb);
    try w.commit(testing.io, second);
    try w.commit(testing.io, first); // Prefix closed: durable already.
    try w.commit(testing.io, second);
    try w.commit(testing.io, 0); // Nothing to wait for.
    try testing.expectEqual(second, w.durable_lsn);
    try testing.expectEqual(@as(u64, 1), w.stats.syncs);
    try testing.expectEqual(@as(u64, 4), w.stats.commits);
}

test "commit: eight committers share syncs and all return durable" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = undefined;
    try fx.open_ok(&w, tmp.dir, commit_options(20, frame.frame_bytes_max));
    defer w.deinit(testing.io, testing.allocator);

    var slots: [committers_count]Slot = undefined;
    assert(w.stats.syncs == 0);
    assert(slots.len == 8);
    try append_batch(&w, &slots);
    try run_batch(&w, testing.io, &slots);
    for (slots) |slot| {
        try testing.expectEqual(@as(?anyerror, null), slot.result);
        try testing.expect(w.durable_lsn >= slot.upto);
    }
    w.check_invariants();
    try testing.expectEqual(@as(u64, committers_count), w.stats.commits);
    try testing.expect(w.stats.syncs >= 1);
    try testing.expect(w.stats.syncs < w.stats.commits);
    try testing.expectEqual(slots[committers_count - 1].upto, w.durable_lsn);
}

test "commit: a failed leader sync reaches its whole batch and latches the writer" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var fio: fault_io.FaultIo = undefined;
    const plan: fault_io.Plan = .{
        .write = .none,
        .read = .none,
        .after_calls = 0,
        .sync_fail_after = 0,
    };
    fault_io.FaultIo.init(&fio, testing.io, plan);
    var w: Writer = undefined;
    try fx.open_ok(&w, tmp.dir, commit_options(20, frame.frame_bytes_max));
    defer w.deinit(testing.io, testing.allocator);

    var slots: [committers_count]Slot = undefined;
    assert(fio.sync_calls == 0);
    assert(!w.failed);
    try append_batch(&w, &slots);
    try run_batch(&w, fio.io(), &slots);
    var io_errors: usize = 0;
    for (slots) |slot| {
        const err = slot.result orelse return error.TestUnexpectedResult;
        if (err == error.InputOutput) {
            io_errors += 1;
        } else {
            try testing.expectEqual(error.Failed, err);
        }
    }
    try testing.expect(io_errors >= 1); // The leader, and with real overlap its followers.
    try testing.expectEqual(@as(Lsn, 0), w.durable_lsn); // Never advanced.
    try testing.expectEqual(@as(u32, 1), fio.sync_calls); // Never retried.
    try testing.expectError(error.Failed, w.commit(fio.io(), slots[0].upto));
    try testing.expectEqual(@as(u32, 1), fio.sync_calls);
    w.check_invariants();
}

test "commit: pending bytes at the threshold skip the window" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = undefined;
    var options = commit_options(10_000, frame.frame_bytes_max);
    options.segment_bytes_max = 8 << 20; // No rotation: a rotation would sync and hide the test.
    try fx.open_ok(&w, tmp.dir, options);
    defer w.deinit(testing.io, testing.allocator);

    assert(w.durable_lsn == 0);
    assert(w.options.group_commit_window.nanoseconds > 0);
    const big = try testing.allocator.alloc(u8, 400_000);
    defer testing.allocator.free(big);

    @memset(big, 0x5a);
    var last: Lsn = 0;
    for (0..3) |_| last = try w.append(testing.io, .record, big);
    const started = Io.Clock.awake.now(testing.io);
    try w.commit(testing.io, last);
    const waited = started.durationTo(Io.Clock.awake.now(testing.io));
    const limit = Io.Duration.fromSeconds(5);
    try testing.expect(waited.nanoseconds < limit.nanoseconds); // The 10 s window was skipped.
    try testing.expectEqual(last, w.durable_lsn);
}

test "commit: no allocation after init" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var w: Writer = undefined;
    const options = commit_options(1, frame.frame_bytes_max);
    try Writer.init(&w, testing.io, failing.allocator(), tmp.dir, options);
    defer w.deinit(testing.io, failing.allocator());

    failing.fail_index = failing.alloc_index; // Armed: any further allocation fails.
    const allocs = failing.alloc_index;
    var slots: [committers_count]Slot = undefined;
    assert(allocs == failing.alloc_index);
    assert(failing.fail_index == allocs);
    try append_batch(&w, &slots);
    try run_batch(&w, testing.io, &slots);
    for (slots) |slot| try testing.expectEqual(@as(?anyerror, null), slot.result);
    try testing.expectEqual(allocs, failing.alloc_index);
}

const GroupFixture = struct {
    group: group_commit.Group = .{},
    stats: group_commit.Stats = .{},
    durable_lsn: Lsn = 0,
    failed: bool = false,

    fn enter(self: *GroupFixture, upto: Lsn) group_commit.Error!group_commit.Turn {
        assert(upto >= frame.lsn_first);
        assert(self.durable_lsn <= upto or self.durable_lsn > 0);
        return self.group.enter(testing.io, &self.stats, upto, &self.durable_lsn, &self.failed);
    }

    fn finish(self: *GroupFixture, outcome: group_commit.Outcome) void {
        assert(self.group.leader_active);
        assert(self.stats.syncs <= self.stats.commits + 1);
        self.group.finish(
            testing.io,
            &self.stats,
            &self.durable_lsn,
            &self.failed,
            outcome,
        );
    }
};

test "group: a durable LSN is done, an undurable one leads, success wakes and counts" {
    var fixture: GroupFixture = .{ .durable_lsn = 50 };
    try testing.expectEqual(group_commit.Turn.done, try fixture.enter(40)); // Durable follower.
    try testing.expectEqual(@as(u64, 1), fixture.stats.commits);
    try testing.expectEqual(group_commit.Turn.leader, try fixture.enter(60));
    try testing.expect(fixture.group.leader_active);
    fixture.finish(.{ .synced = 80 });
    try testing.expect(!fixture.group.leader_active);
    try testing.expectEqual(@as(Lsn, 80), fixture.durable_lsn);
    try testing.expectEqual(@as(u64, 1), fixture.stats.syncs);
    try testing.expectEqual(@as(u64, 2), fixture.stats.commits);
    try testing.expectEqual(group_commit.Turn.done, try fixture.enter(60));
}

test "group: a failed batch latches and later committers get Failed, not the batch error" {
    var fixture: GroupFixture = .{};
    try testing.expectEqual(group_commit.Turn.leader, try fixture.enter(10));
    fixture.finish(.{ .failed = error.InputOutput });
    try testing.expect(fixture.failed);
    try testing.expectEqual(@as(?group_commit.Error, error.InputOutput), fixture.group.batch_error);
    try testing.expectEqual(@as(Lsn, 0), fixture.durable_lsn);
    try testing.expectError(error.Failed, fixture.enter(10)); // Arrived after the batch.
    try testing.expectError(error.Failed, fixture.enter(20));
    try testing.expectEqual(@as(u64, 0), fixture.stats.commits);
}

test "group: an abandoned leader hands leadership to the next committer" {
    var fixture: GroupFixture = .{};
    try testing.expectEqual(group_commit.Turn.leader, try fixture.enter(10));
    fixture.finish(.abandoned);
    try testing.expect(!fixture.failed); // Not latched: nothing was learned about the disk.
    try testing.expectEqual(@as(u64, 0), fixture.stats.syncs);
    try testing.expectEqual(@as(Lsn, 0), fixture.durable_lsn);
    try testing.expectEqual(group_commit.Turn.leader, try fixture.enter(10));
    fixture.finish(.{ .synced = 10 });
    try testing.expectEqual(@as(Lsn, 10), fixture.durable_lsn);
}

/// Tasks that commit while one task appends; see the test below.
const Overlap = struct {
    w: *Writer,
    /// LSN of the last frame whose `append` has returned.
    appended: std.atomic.Value(Lsn) = .init(0),
    done: std.atomic.Value(bool) = .init(false),
    failure: std.atomic.Value(bool) = .init(false),
    commits: std.atomic.Value(u32) = .init(0),

    const records: u32 = 3000;

    fn append_all(self: *Overlap) void {
        defer self.done.store(true, .release);
        assert(self.w.last_lsn == 0);
        assert(!self.failure.raw);
        for (0..records) |i| {
            const payload = fx.payload_of(i, i % 200);
            const lsn = self.w.append(testing.io, .record, payload) catch {
                return self.failure.store(true, .release);
            };
            self.appended.store(lsn, .release);
            // On a slow disk a segment is full before a sync that others began has ended. After
            // this one there is still room in it, for the note of how far the log is synced.
            if (i % 100 == 0) self.w.commit(testing.io, lsn) catch {
                return self.failure.store(true, .release);
            };
        }
    }

    fn commit_all(self: *Overlap) void {
        assert(records >= 1);
        for (0..1 << 24) |_| {
            const last = self.done.load(.acquire);
            const upto = self.appended.load(.acquire);
            self.w.commit(testing.io, upto) catch return self.failure.store(true, .release);
            if (self.w.durable() < upto) return self.failure.store(true, .release);
            _ = self.commits.fetchAdd(1, .monotonic);
            if (last) return;
        }
        assert(self.done.load(.acquire)); // The appender ends long before.
    }
};

test "commit: any number of tasks commit while one appends and rotates" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var options = fx.options(1024, 4000, .fsync);
    options.tail_rule = .synced_frames;
    var w: Writer = undefined;
    try fx.open_ok(&w, tmp.dir, options);
    var overlap: Overlap = .{ .w = &w };
    {
        defer w.deinit(testing.io, testing.allocator);
        var group: Io.Group = .init;
        for (0..4) |_| {
            group.concurrent(testing.io, Overlap.commit_all, .{&overlap}) catch {
                group.async(testing.io, Overlap.commit_all, .{&overlap}); // Without threads.
            };
        }
        overlap.append_all();
        try group.await(testing.io);
        try testing.expect(!overlap.failure.raw);
        try testing.expect(w.durable_lsn >= overlap.appended.raw);
        w.check_invariants();
        try testing.expect(w.live_count >= 50);
        try testing.expect(overlap.commits.raw >= 4);
    }
    var rd: reader.Reader = undefined;
    try reader.Reader.open(&rd, testing.io, testing.allocator, tmp.dir, .{
        .segments_max = 1024,
        .sync_policy = .none,
        .tail_rule = .synced_frames,
    });
    defer rd.deinit(testing.io, testing.allocator);
    var found: usize = 0;
    var synced: u32 = 0;
    for (0..2 * Overlap.records) |_| {
        const f = (try rd.next(testing.io)) orelse break;
        if (f.frame_type == .synced) {
            synced += 1;
            continue;
        }
        try testing.expectEqualSlices(u8, fx.payload_of(found, found % 200), f.payload);
        found += 1;
    }
    try testing.expectEqual(@as(usize, Overlap.records), found);
    try testing.expect(synced >= 1);
}
