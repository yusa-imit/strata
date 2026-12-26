//! Contract tests of `savepoint.zig`: back to a savepoint, with pages in memory and in the log.

const std = @import("std");
const testing = std.testing;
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
