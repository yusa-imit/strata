//! Contract tests of `savepoint.zig`: back to a savepoint, with pages in memory and in the log.

const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const fixtures = @import("store_fixtures.zig");
const Store = fixtures.Store;
const Transaction = @import("transaction.zig").Transaction;

const gpa = testing.allocator;
const io = testing.io;

test "savepoint: back to one takes back changes, new pages and frees since" {
    var store: Store = undefined;
    try store.open_memory(gpa, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    const a = try fixtures.create(&tx, io, 1);
    const b = try fixtures.create(&tx, io, 2);
    try tx.commit(io);
    try fixtures.begin(&store, io, &tx);
    try fixtures.put(&tx, io, a, 10);
    const first = try tx.savepoint_begin();
    try testing.expectEqual(1, first);
    try fixtures.put(&tx, io, a, 11);
    try fixtures.put(&tx, io, b, 20);
    const c = try fixtures.create(&tx, io, 30);
    const second = try tx.savepoint_begin();
    try tx.free(io, b);
    try fixtures.put(&tx, io, c, 31);
    try tx.savepoint_rollback(io, second);
    try testing.expectEqual(20, try fixtures.get(&tx, io, b));
    try testing.expectEqual(30, try fixtures.get(&tx, io, c));
    try tx.savepoint_rollback(io, first);
    try testing.expectEqual(10, try fixtures.get(&tx, io, a));
    try testing.expectEqual(2, try fixtures.get(&tx, io, b));
    try testing.expectError(error.Corrupted, tx.read(io, c));
    // The savepoint is still there, and works once more.
    try fixtures.put(&tx, io, a, 12);
    try tx.savepoint_rollback(io, first);
    try testing.expectEqual(10, try fixtures.get(&tx, io, a));
    try tx.commit(io);
    try testing.expectEqual(10, try fixtures.last(&store, io, a));
    try testing.expectEqual(2, try fixtures.last(&store, io, b));
}

test "savepoint: released, its changes belong to the one before" {
    var store: Store = undefined;
    try store.open_memory(gpa, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    const a = try fixtures.create(&tx, io, 1);
    const outer = try tx.savepoint_begin();
    try fixtures.put(&tx, io, a, 2);
    const inner = try tx.savepoint_begin();
    try fixtures.put(&tx, io, a, 3);
    tx.savepoint_release(inner);
    try fixtures.put(&tx, io, a, 4);
    const again = try tx.savepoint_begin();
    try testing.expectEqual(inner, again);
    try fixtures.put(&tx, io, a, 5);
    try tx.savepoint_rollback(io, again);
    try testing.expectEqual(4, try fixtures.get(&tx, io, a));
    try tx.savepoint_rollback(io, outer);
    try testing.expectEqual(1, try fixtures.get(&tx, io, a));
    tx.savepoint_release(outer);
    try testing.expectEqual(0, tx.points.undo.items.len);
    try tx.commit(io);
    try testing.expectEqual(1, try fixtures.last(&store, io, a));
}

test "savepoint: a page of the last commit that was freed and used again comes back" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.patient());
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    var ids: [4]u32 = undefined;
    for (&ids, 1..) |*id, value| id.* = try fixtures.create(&tx, io, value);
    try tx.commit(io);
    try fixtures.begin(&store, io, &tx);
    const level = try tx.savepoint_begin();
    for (ids) |id| try tx.free(io, id);
    var fresh: [40]u32 = undefined; // So many that the first ones wait in the log.
    for (&fresh, 100..) |*id, value| id.* = try fixtures.create(&tx, io, value);
    try testing.expectEqual(ids[3], fresh[0]);
    try testing.expect(store.stats.pages_spilled > 0);
    try tx.savepoint_rollback(io, level);
    for (ids, 1..) |id, value| try testing.expectEqual(value, try fixtures.get(&tx, io, id));
    try tx.commit(io);
    for (ids, 1..) |id, value| try testing.expectEqual(value, try fixtures.last(&store, io, id));
}

/// The value of a page as it was at a savepoint.
fn get_at(tx: *Transaction, id: u32, level: u32) !u64 {
    assert(level >= 1);
    assert(level <= tx.points.level());
    const view = try tx.read_at(io, id, level);
    defer tx.release(io, view);
    assert(view.id == id);
    return fixtures.value_of(view.bytes);
}

test "savepoint: a page reads as it was at one while it goes on changing" {
    var store: Store = undefined;
    try store.open_memory(gpa, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    const a = try fixtures.create(&tx, io, 1);
    const b = try fixtures.create(&tx, io, 2);
    try tx.commit(io);
    try fixtures.begin(&store, io, &tx);
    try fixtures.put(&tx, io, a, 10);
    const outer = try tx.savepoint_begin();
    try testing.expectEqual(10, try get_at(&tx, a, outer));
    try testing.expectEqual(2, try get_at(&tx, b, outer));
    try fixtures.put(&tx, io, a, 11);
    try fixtures.put(&tx, io, b, 20);
    const inner = try tx.savepoint_begin();
    try fixtures.put(&tx, io, a, 12);
    try tx.free(io, b);
    const c = try fixtures.create(&tx, io, 30);
    try testing.expectEqual(b, c);

    try testing.expectEqual(10, try get_at(&tx, a, outer));
    try testing.expectEqual(2, try get_at(&tx, b, outer));
    try testing.expectEqual(11, try get_at(&tx, a, inner));
    try testing.expectEqual(20, try get_at(&tx, b, inner));
    try testing.expectEqual(12, try fixtures.get(&tx, io, a));
    const d = try fixtures.create(&tx, io, 40);
    try testing.expectError(error.Corrupted, tx.read_at(io, d, inner)); // It was not there.

    tx.savepoint_release(inner);
    try testing.expectEqual(10, try get_at(&tx, a, outer));
    try testing.expectEqual(2, try get_at(&tx, b, outer));
    try tx.savepoint_rollback(io, outer);
    try testing.expectEqual(10, try get_at(&tx, a, outer));
    try testing.expectEqual(10, try fixtures.get(&tx, io, a));
    tx.savepoint_release(outer);
    try tx.commit(io);
}

test "savepoint: many small ones keep a page only once for the one around them" {
    var store: Store = undefined;
    try store.open_memory(gpa, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    const a = try fixtures.create(&tx, io, 1);
    const outer = try tx.savepoint_begin();
    for (2..100) |value| {
        const inner = try tx.savepoint_begin();
        try fixtures.put(&tx, io, a, value);
        tx.savepoint_release(inner);
        try testing.expectEqual(1, tx.points.undo.items.len);
    }
    try testing.expectEqual(1, try get_at(&tx, a, outer));
    try tx.savepoint_rollback(io, outer);
    try testing.expectEqual(1, try fixtures.get(&tx, io, a));
    try tx.commit(io);
}

/// What the pages of `ids` have to be, now or at a savepoint.
const Model = struct {
    ids: std.ArrayList(u32),
    values: std.ArrayList(u64),

    fn clone(self: *const Model) !Model {
        assert(self.ids.items.len == self.values.items.len);
        var ids = try self.ids.clone(gpa);
        errdefer ids.deinit(gpa);
        return .{ .ids = ids, .values = try self.values.clone(gpa) };
    }

    fn deinit(self: *Model) void {
        assert(self.ids.items.len == self.values.items.len);
        self.ids.deinit(gpa);
        self.values.deinit(gpa);
    }
};

test "savepoint: random changes under many of them leave each as it was" {
    for (1..13) |seed| try run_random(seed);
}

fn run_random(seed: u64) !void {
    assert(seed >= 1);
    comptime assert(fixtures.small.transaction_pages_max < 10);
    errdefer std.log.err("seed {d}", .{seed});
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small); // It spills all the time.
    defer store.close(io);

    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var now: Model = .{ .ids = .empty, .values = .empty };
    defer now.deinit();
    for (0..8) |_| {
        var tx: Transaction = undefined;
        try fixtures.begin(&store, io, &tx);
        {
            errdefer tx.rollback(io);
            try change_with_savepoints(&tx, random, &now);
        }
        try tx.commit(io);
        for (now.ids.items, now.values.items) |id, value| {
            try testing.expectEqual(value, try fixtures.last(&store, io, id));
        }
    }
    try testing.expect(store.stats.pages_spilled > 0);
}

fn change_with_savepoints(tx: *Transaction, random: std.Random, now: *Model) !void {
    assert(tx.points.level() == 0);
    assert(now.ids.items.len < tx.meta.page_count);
    var saved: std.ArrayList(Model) = .empty;
    defer {
        for (saved.items) |*model| model.deinit();
        saved.deinit(gpa);
    }
    for (0..200) |_| {
        const has_some = now.ids.items.len > 0;
        switch (random.uintLessThan(u32, 16)) {
            0...2 => {
                const value = random.int(u64);
                try now.ids.append(gpa, try fixtures.create(tx, io, value));
                try now.values.append(gpa, value);
            },
            3 => if (has_some) {
                const index = random.uintLessThan(usize, now.ids.items.len);
                try tx.free(io, now.ids.swapRemove(index));
                _ = now.values.swapRemove(index);
            },
            4, 5 => {
                try saved.append(gpa, try now.clone());
                try testing.expectEqual(saved.items.len, try tx.savepoint_begin());
            },
            6 => if (saved.items.len > 0) {
                const index = random.uintLessThan(usize, saved.items.len);
                for (saved.items[index..]) |*model| model.deinit();
                saved.shrinkRetainingCapacity(index);
                tx.savepoint_release(@intCast(index + 1));
            },
            7 => if (saved.items.len > 0) {
                const index = random.uintLessThan(usize, saved.items.len);
                for (saved.items[index + 1 ..]) |*model| model.deinit();
                saved.shrinkRetainingCapacity(index + 1);
                now.deinit();
                now.* = try saved.items[index].clone();
                try tx.savepoint_rollback(io, @intCast(index + 1));
            },
            else => if (has_some) {
                const index = random.uintLessThan(usize, now.ids.items.len);
                now.values.items[index] = random.int(u64);
                try fixtures.put(tx, io, now.ids.items[index], now.values.items[index]);
            },
        }
        assert(tx.points.level() == saved.items.len);
        if (saved.items.len == 0) continue;
        const level = random.uintLessThan(usize, saved.items.len);
        const model = &saved.items[level];
        for (model.ids.items, model.values.items) |id, value| {
            try testing.expectEqual(value, try get_at(tx, id, @intCast(level + 1)));
        }
    }
    try testing.expect(tx.points.undo.items.len <= saved.items.len * tx.pages.count());
}
