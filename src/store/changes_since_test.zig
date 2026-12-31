//! Contract tests of `Snapshot.changes_since`: a copy that is given what has changed between two
//! commits, however many there were, is as the second one. And of `Store.close_lsn`, by which
//! whoever keeps such changes knows that none is missing.

const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const change_some = @import("changes_test.zig").change_some;
const changes = @import("changes.zig");
const expect_same = @import("changes_test.zig").expect_same;
const fixtures = @import("store_fixtures.zig");
const Snapshot = fixtures.Snapshot;
const Store = fixtures.Store;
const Transaction = fixtures.Transaction;

const gpa = testing.allocator;
const io = testing.io;
const copy_name = "copy.db";

/// Makes `twin`, which is as `from`, what `to` is. Returns how many bytes that took.
fn catch_up(twin: *Store, from: *const Snapshot, to: *const Snapshot, bytes_max: usize) !usize {
    assert(twin != to.store);
    assert(from.store == to.store);
    var parts = try to.changes_since(io, from);
    defer parts.deinit();
    var tx: Transaction = undefined;
    try fixtures.begin(twin, io, &tx);
    errdefer tx.rollback(io);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    var bytes_count: usize = 0;
    while (try parts.next(io, gpa, &bytes, bytes_max)) {
        try testing.expect(bytes.items.len <= bytes_max);
        try tx.apply_changes(io, bytes.items);
        bytes_count += bytes.items.len;
        bytes.clearRetainingCapacity();
    }
    assert(parts.is_over);
    try tx.commit(io);
    return bytes_count;
}

fn commit_some(store: *Store, random: std.Random, ids: *std.ArrayList(u32)) !void {
    assert(!store.writing);
    var saved = try ids.clone(gpa);
    defer saved.deinit(gpa);
    var tx: Transaction = undefined;
    try fixtures.begin(store, io, &tx);
    errdefer tx.rollback(io);
    try change_some(&tx, random, ids);
    if (random.uintLessThan(u32, 6) > 0) return tx.commit(io);
    tx.rollback(io);
    std.mem.swap(std.ArrayList(u32), &saved, ids);
    assert(!store.writing);
}

test "changes since: a copy that gets them is the same, also after the store was closed" {
    for (1..13) |seed| try run_life(seed);
}

fn run_life(seed: u64) !void {
    assert(seed >= 1);
    comptime assert(fixtures.small.transaction_pages_max < 10);
    errdefer std.log.err("seed {d}", .{seed});
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    var one: Store = undefined;
    try one.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer one.close(io);
    for (0..random.uintLessThan(usize, 20)) |_| try commit_some(&one, random, &ids);

    var from = try one.begin_read(io);
    var is_reading = true;
    defer if (is_reading) from.end(io);
    try from.copy_to(io, tmp.dir, copy_name, .none);
    var twin: Store = undefined;
    try twin.open(io, gpa, tmp.dir, copy_name, fixtures.small);
    defer twin.close(io);
    var write_backs: u64 = 0;
    for (0..60) |_| {
        for (0..random.uintLessThan(usize, 7)) |_| try commit_some(&one, random, &ids);
        var to = try one.begin_read(io);
        {
            errdefer to.end(io);
            const least = changes.part_bytes_min(one.page_size);
            const bytes_max = random.intRangeAtMost(usize, least, 20 * least);
            _ = try catch_up(&twin, &from, &to, bytes_max);
            try expect_same(&one, &twin);
        }
        from.end(io);
        from = to;
        if (random.uintLessThan(u32, 10) > 0) continue;

        is_reading = false;
        from.end(io);
        write_backs += one.stats.write_backs;
        const lsn = one.close_lsn(io);
        try one.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
        from = try one.begin_read(io);
        is_reading = true;
        try testing.expectEqual(lsn, from.lsn);
    }
    try testing.expect(write_backs + one.stats.write_backs > 0);
}

test "changes since: many commits that change one page are told once" {
    var one: Store = undefined;
    try one.open_memory(gpa, fixtures.small);
    defer one.close(io);
    var twin: Store = undefined;
    try twin.open_memory(gpa, fixtures.small);
    defer twin.close(io);
    var ids: [10]u32 = undefined;
    for ([_]*Store{ &one, &twin }) |store| {
        var tx: Transaction = undefined;
        try fixtures.begin(store, io, &tx);
        for (&ids) |*id| id.* = try fixtures.create(&tx, io, 7);
        try tx.commit(io);
    }
    var from = try one.begin_read(io);
    defer from.end(io);
    for (0..100) |value| {
        var tx: Transaction = undefined;
        try fixtures.begin(&one, io, &tx);
        try fixtures.put(&tx, io, ids[value % 2], value);
        try tx.commit(io);
    }
    var to = try one.begin_read(io);
    defer to.end(io);
    const least = changes.part_bytes_min(one.page_size);
    try testing.expect(try catch_up(&twin, &from, &to, 1 << 20) <= 2 * least);
    try expect_same(&one, &twin);
    try testing.expectEqual(98, try fixtures.last(&twin, io, ids[0]));
    // Nothing has changed since `to`.
    try testing.expectEqual(0, try catch_up(&twin, &to, &to, 1 << 20));
}

test "changes since: a page that went and came back is told in whole" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var one: Store = undefined;
    try one.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer one.close(io);
    var tx: Transaction = undefined;
    try fixtures.begin(&one, io, &tx);
    var ids: [200]u32 = undefined; // More than one trunk of 512 bytes names.
    for (&ids, 0..) |*id, index| id.* = try fixtures.create(&tx, io, index);
    try tx.commit(io);
    try fixtures.begin(&one, io, &tx);
    for (ids[1..]) |id| try tx.free(io, id);
    try tx.commit(io);

    var from = try one.begin_read(io);
    defer from.end(io);
    try from.copy_to(io, tmp.dir, copy_name, .none); // It has zeros on the free pages.
    var twin: Store = undefined;
    try twin.open(io, gpa, tmp.dir, copy_name, fixtures.small);
    defer twin.close(io);
    try fixtures.begin(&one, io, &tx);
    for (0..150) |index| _ = try fixtures.create(&tx, io, index); // As one of them was before.
    try tx.commit(io);
    var to = try one.begin_read(io);
    defer to.end(io);
    try testing.expect(try catch_up(&twin, &from, &to, 1 << 20) > 150 * 400);
    try expect_same(&one, &twin);
}

const Shared = struct {
    store: Store,
    ids: [12]u32,
    is_done: std.atomic.Value(bool) = .init(false),
    result: anyerror!void = {},
};

/// Gives a number to all pages in each commit.
fn write(shared: *Shared) !void {
    defer shared.is_done.store(true, .release);
    assert(shared.ids.len >= 1);
    assert(!shared.is_done.load(.monotonic));
    for (1..300) |number| {
        var tx: Transaction = undefined;
        try fixtures.begin(&shared.store, io, &tx);
        errdefer tx.rollback(io);
        for (shared.ids) |id| try fixtures.put(&tx, io, id, number);
        try tx.commit(io);
    }
}

fn run_writer(shared: *Shared) void {
    assert(!shared.is_done.load(.monotonic));
    shared.result = write(shared);
    assert(shared.is_done.load(.monotonic));
}

test "changes since: beside somebody who writes, each step ends at a commit" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var shared: Shared = .{ .store = undefined, .ids = undefined };
    try shared.store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer shared.store.close(io);
    var tx: Transaction = undefined;
    try fixtures.begin(&shared.store, io, &tx);
    for (&shared.ids) |*id| id.* = try fixtures.create(&tx, io, 0);
    try tx.commit(io);
    var from = try shared.store.begin_read(io);
    defer from.end(io);
    try from.copy_to(io, tmp.dir, copy_name, .none);
    var twin: Store = undefined;
    try twin.open(io, gpa, tmp.dir, copy_name, fixtures.small);
    defer twin.close(io);

    const writer = try std.Thread.spawn(.{}, run_writer, .{&shared});
    const followed = follow(&shared, &from, &twin);
    writer.join();
    try followed;
    try shared.result;
    try testing.expect(shared.store.stats.write_backs > 0);
    var to = try shared.store.begin_read(io);
    defer to.end(io);
    _ = try catch_up(&twin, &from, &to, 1 << 20);
    try expect_same(&shared.store, &twin);
}

fn follow(shared: *Shared, from: *Snapshot, twin: *Store) !void {
    assert(from.store == &shared.store);
    assert(twin != from.store);
    while (!shared.is_done.load(.acquire)) {
        var to = try shared.store.begin_read(io);
        errdefer to.end(io);
        _ = try catch_up(twin, from, &to, 1 << 20);
        const number = try fixtures.see(&to, io, shared.ids[0]);
        for (shared.ids) |id| try testing.expectEqual(number, try fixtures.last(twin, io, id));
        from.end(io);
        from.* = to;
    }
}
