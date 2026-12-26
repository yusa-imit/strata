//! Contract tests of `copy.zig`: which commit a copy has, what becomes of free pages, and that a
//! copy is a store like any other. What a power cut leaves is in `testing/copy_power_test.zig`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const fixtures = @import("store_fixtures.zig");
const Store = fixtures.Store;
const Transaction = @import("transaction.zig").Transaction;

const gpa = testing.allocator;
const io = testing.io;
const copy_name = "copy.db";

test "copy: one commit, while a transaction is open and others have come after" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    var ids: [40]u32 = undefined;
    for (&ids, 0..) |*id, index| id.* = try fixtures.create(&tx, io, index); // More than fit.
    try tx.commit(io);
    var snapshot = try store.begin_read(io);
    defer snapshot.end(io);

    for (1..5) |round| {
        try fixtures.begin(&store, io, &tx);
        for (ids) |id| try fixtures.put(&tx, io, id, 1000 * round);
        _ = try fixtures.create(&tx, io, round);
        try tx.commit(io);
    }
    try fixtures.begin(&store, io, &tx);
    defer tx.rollback(io);

    try fixtures.put(&tx, io, ids[0], 9999);
    try snapshot.copy_to(io, tmp.dir, copy_name, .none);

    var copied: Store = undefined;
    var options = fixtures.small;
    options.create = false;
    try copied.open(io, gpa, tmp.dir, copy_name, options);
    defer copied.close(io);

    var there = try copied.begin_read(io);
    defer there.end(io);

    try testing.expectEqual(42, (try there.counts(io)).pages);
    try testing.expectEqual(try snapshot.counts(io), try there.counts(io));
    for (ids, 0..) |id, index| try testing.expectEqual(index, try fixtures.see(&there, io, id));
}

test "copy: free pages stay free, whether anybody has written them or not" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    var ids: [300]u32 = undefined; // More than one trunk of 512 bytes names.
    for (&ids, 0..) |*id, index| id.* = try fixtures.create(&tx, io, index);
    for (ids[1..200]) |id| try tx.free(io, id); // No commit ever had them.
    try tx.commit(io);
    try fixtures.begin(&store, io, &tx);
    for (ids[200..299]) |id| try tx.free(io, id);
    try tx.commit(io);
    var snapshot = try store.begin_read(io);
    defer snapshot.end(io);

    const counts = try snapshot.counts(io);
    try testing.expectEqual(302, counts.pages);
    try testing.expectEqual(298, counts.free);
    try snapshot.copy_to(io, tmp.dir, copy_name, .none);

    var copied: Store = undefined;
    try copied.open(io, gpa, tmp.dir, copy_name, fixtures.small);
    defer copied.close(io);

    try testing.expectEqual(0, try fixtures.last(&copied, io, ids[0]));
    try testing.expectEqual(299, try fixtures.last(&copied, io, ids[299]));
    try fixtures.begin(&copied, io, &tx);
    for (0..298) |value| { // All of them can be used, and the file does not grow.
        const id = try fixtures.create(&tx, io, value);
        try testing.expect(id < counts.pages);
    }
    try tx.commit(io);
    var there = try copied.begin_read(io);
    defer there.end(io);

    try testing.expectEqual(fixtures.Counts{ .pages = 302, .free = 0 }, try there.counts(io));
}

test "copy: a store with nothing in it, from memory, and a copy of the copy" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open_memory(gpa, fixtures.small);
    try copy_last(&store, tmp.dir, "0");
    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    for (0..9) |value| _ = try fixtures.create(&tx, io, value);
    try tx.free(io, 5);
    try tx.commit(io);
    try copy_last(&store, tmp.dir, copy_name);
    store.close(io);
    try store.open(io, gpa, tmp.dir, copy_name, fixtures.small);
    try testing.expectEqual(8, try fixtures.last(&store, io, 10));
    try testing.expectEqual(fixtures.Counts{ .pages = 11, .free = 1 }, try counts_of(&store));
    store.close(io);

    var from: [1]u8 = "0".*;
    for (1..6) |round| {
        try store.open(io, gpa, tmp.dir, &from, fixtures.small);
        defer store.close(io);

        try fixtures.begin(&store, io, &tx);
        try testing.expectEqual(round + 1, try fixtures.create(&tx, io, round));
        try tx.commit(io);
        from[0] += 1;
        try copy_last(&store, tmp.dir, &from);
    }
    try store.open(io, gpa, tmp.dir, "5", fixtures.small);
    defer store.close(io);

    for (1..6) |round| {
        try testing.expectEqual(round, try fixtures.last(&store, io, @intCast(round + 1)));
    }
}

test "copy: a file that is there stays as it is" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = copy_name, .data = "mine" });
    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer store.close(io);

    try testing.expectError(error.AlreadyExists, copy_last(&store, tmp.dir, copy_name));
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("mine", try tmp.dir.readFile(io, copy_name, &buffer));
    // Its own file, which it holds.
    try testing.expectError(error.WouldBlock, copy_last(&store, tmp.dir, fixtures.name));
    try testing.expectEqual(2, (try counts_of(&store)).pages);
}

fn copy_last(store: *Store, dir: std.Io.Dir, name: []const u8) !void {
    assert(name.len >= 1);
    var snapshot = try store.begin_read(io);
    defer snapshot.end(io);

    try snapshot.copy_to(io, dir, name, .none);
    assert(snapshot.is_newest(io));
}

fn counts_of(store: *Store) !fixtures.Counts {
    var snapshot = try store.begin_read(io);
    defer snapshot.end(io);

    assert(snapshot.is_newest(io));
    assert(snapshot.store == store);
    return snapshot.counts(io);
}
