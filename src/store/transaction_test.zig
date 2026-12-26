//! Contract tests of `transaction.zig`: free pages, limits, spilled pages, and what a failure
//! leaves.

const std = @import("std");
const testing = std.testing;
const fixtures = @import("store_fixtures.zig");
const Store = fixtures.Store;
const Transaction = @import("transaction.zig").Transaction;

const gpa = testing.allocator;
const io = testing.io;

test "transaction: freed pages are used again, and a rollback gives them back" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    var ids: [300]u32 = undefined; // More than two trunks of 120.
    for (&ids, 0..) |*id, index| id.* = try fixtures.create(&tx, io, index);
    try tx.commit(io);
    try fixtures.begin(&store, io, &tx);
    for (ids[10..]) |id| try tx.free(io, id);
    try testing.expectEqual(290, tx.meta.free_count);
    tx.rollback(io);
    for (ids, 0..) |id, index| try testing.expectEqual(index, try fixtures.last(&store, io, id));

    try fixtures.begin(&store, io, &tx);
    for (ids[10..]) |id| try tx.free(io, id);
    try tx.commit(io);
    try fixtures.begin(&store, io, &tx);
    const count = tx.meta.page_count;
    var seen: [303]bool = @splat(false);
    for (0..290) |index| {
        const id = try fixtures.create(&tx, io, 1000 + index);
        try testing.expect(!seen[id]);
        seen[id] = true;
    }
    try testing.expectEqual(0, tx.meta.free_count);
    try testing.expectEqual(count, tx.meta.page_count);
    try testing.expectEqual(count, try fixtures.create(&tx, io, 5));
    try tx.commit(io);
    for (ids[0..10], 0..) |id, index| {
        try testing.expect(!seen[id]);
        try testing.expectEqual(index, try fixtures.last(&store, io, id));
    }
}

test "transaction: a full store says so, and a rollback makes room" {
    var store: Store = undefined;
    var options = fixtures.small;
    options.page_count_max = 5;
    try store.open_memory(gpa, options);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    for (0..3) |index| _ = try fixtures.create(&tx, io, index);
    try testing.expectError(error.NoSpaceLeft, fixtures.create(&tx, io, 9));
    tx.rollback(io);
    try fixtures.begin(&store, io, &tx);
    for (0..3) |index| _ = try fixtures.create(&tx, io, index);
    try tx.commit(io);
    try testing.expectEqual(2, try fixtures.last(&store, io, 4));
}

test "transaction: pages that were spilled come back, and change again" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.patient());
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    var ids: [50]u32 = undefined;
    for (&ids, 0..) |*id, index| id.* = try fixtures.create(&tx, io, index);
    const held = try tx.write(io, ids[0]);
    fixtures.fill(held.bytes, 100);
    for (ids[1..], 1..) |id, index| {
        try testing.expectEqual(index, try fixtures.get(&tx, io, id));
        if (index % 3 == 0) try fixtures.put(&tx, io, id, 100 + index);
    }
    try testing.expectEqual(100, try fixtures.value_of(held.bytes)); // Held, so it stayed.
    tx.release_edit(held);
    try testing.expect(tx.resident <= fixtures.small.transaction_pages_max);
    try tx.commit(io);
    for (ids, 0..) |id, index| {
        const expected = if (index % 3 == 0) 100 + index else index;
        try testing.expectEqual(expected, try fixtures.last(&store, io, id));
    }
}

test "transaction: one that changed nothing writes nothing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    try testing.expectError(error.Corrupted, tx.read(io, 2));
    try testing.expectError(error.Corrupted, tx.write(io, 1 << 31));
    try tx.commit(io);
    try testing.expect(fixtures.is_one_file(io, tmp.dir));
    try testing.expectEqual(0, store.stats.commits);
}
