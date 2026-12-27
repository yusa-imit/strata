//! Contract tests of `changes.zig`: another store that makes the same changes has the same pages.

const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const changes = @import("changes.zig");
const fixtures = @import("store_fixtures.zig");
const Store = fixtures.Store;
const Transaction = fixtures.Transaction;

const gpa = testing.allocator;
const io = testing.io;

/// Every page that somebody could read, and what the store counts.
pub fn expect_same(one: *Store, other: *Store) !void {
    assert(one != other);
    assert(one.page_size == other.page_size);
    var a = try one.begin_read(io);
    defer a.end(io);
    var b = try other.begin_read(io);
    defer b.end(io);
    try testing.expectEqual(try a.read_meta(io), try b.read_meta(io));
    const meta = try a.read_meta(io);
    var is_free = try @import("copy.zig").free_pages(&a, io, meta);
    defer is_free.deinit(gpa);
    for (fixtures.page_id_first..meta.page_count) |id| {
        if (is_free.isSet(id)) continue;
        const left = try a.read(io, @intCast(id));
        defer a.release(io, left);
        const right = try b.read(io, @intCast(id));
        defer b.release(io, right);
        try testing.expectEqual(left.page_type(), right.page_type());
        const from = fixtures.page_header_size;
        try testing.expectEqualSlices(u8, left.bytes[from..], right.bytes[from..]);
    }
}

/// Makes the transaction of `from` in `to` as well, then commits both.
pub fn commit_both(tx: *Transaction, to: *Store) !usize {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    const has_changes = try tx.write_changes(io, gpa, &bytes, 1 << 24);
    var note: fixtures.Note = undefined;
    io.random(&note);
    tx.note_set(note);
    try tx.commit(io);

    assert(has_changes == (bytes.items.len > 0));
    assert(tx.store != to);
    var twin: Transaction = undefined;
    try fixtures.begin(to, io, &twin);
    errdefer twin.rollback(io);
    if (has_changes) try twin.apply_changes(io, bytes.items);
    twin.note_set(note);
    try twin.commit(io);
    return bytes.items.len;
}

/// A random transaction: pages come, change, a little or altogether, and go, some of it under
/// savepoints that are rolled back or released.
pub fn change_some(tx: *Transaction, random: std.Random, ids: *std.ArrayList(u32)) !void {
    assert(tx.points.level() == 0);
    assert(ids.items.len < tx.meta.page_count);
    var saved = try ids.clone(gpa);
    defer saved.deinit(gpa);
    const level: ?u32 = if (random.boolean()) try tx.savepoint_begin() else null;
    for (0..random.uintLessThan(usize, 30)) |_| {
        const has_some = ids.items.len > 0;
        switch (random.uintLessThan(u32, 8)) {
            0, 1 => try ids.append(gpa, try fixtures.create(tx, io, random.int(u64))),
            2 => if (has_some) {
                const id = ids.swapRemove(random.uintLessThan(usize, ids.items.len));
                try tx.free(io, id);
            },
            3 => if (has_some) {
                const id = ids.items[random.uintLessThan(usize, ids.items.len)];
                try fixtures.put(tx, io, id, random.int(u64));
            },
            else => if (has_some) {
                const id = ids.items[random.uintLessThan(usize, ids.items.len)];
                const edit = try tx.write(io, id);
                defer tx.release_edit(edit);
                const from = fixtures.page_header_size;
                edit.bytes[random.intRangeLessThan(usize, from, edit.bytes.len)] = random.int(u8);
            },
        }
    }
    const number = level orelse return;
    if (random.boolean()) return tx.savepoint_release(number);
    try tx.savepoint_rollback(io, number);
    std.mem.swap(std.ArrayList(u32), &saved, ids);
}

test "changes: a store that makes the same changes is the same" {
    for (1..9) |seed| try run_both(seed);
}

fn run_both(seed: u64) !void {
    assert(seed >= 1);
    comptime assert(fixtures.small.transaction_pages_max < 10);
    errdefer std.log.err("seed {d}", .{seed});
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var one: Store = undefined;
    try one.open(io, gpa, tmp.dir, fixtures.name, fixtures.small); // It spills all the time.
    defer one.close(io);
    var other: Store = undefined;
    try other.open_memory(gpa, fixtures.small);
    defer other.close(io);

    var prng = std.Random.DefaultPrng.init(seed);
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    for (0..150) |_| {
        var tx: Transaction = undefined;
        try fixtures.begin(&one, io, &tx);
        {
            errdefer tx.rollback(io);
            try change_some(&tx, prng.random(), &ids);
        }
        _ = try commit_both(&tx, &other);
        try expect_same(&one, &other);
    }
    try testing.expect(one.stats.pages_spilled > 0);
    try testing.expect(one.stats.write_backs > 0);
}

test "changes: a few bytes stay a few bytes, and nothing is nothing" {
    var one: Store = undefined;
    try one.open_memory(gpa, fixtures.small);
    defer one.close(io);
    var other: Store = undefined;
    try other.open_memory(gpa, fixtures.small);
    defer other.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&one, io, &tx);
    const id = try fixtures.create(&tx, io, 5);
    _ = try commit_both(&tx, &other);

    try fixtures.begin(&one, io, &tx);
    {
        const edit = try tx.write(io, id);
        defer tx.release_edit(edit);
        edit.bytes[100] +%= 1;
    }
    try testing.expect(try commit_both(&tx, &other) < 50);

    try fixtures.begin(&one, io, &tx);
    tx.release_edit(try tx.write(io, id)); // It could have changed.
    try testing.expectEqual(0, try commit_both(&tx, &other));
    try expect_same(&one, &other);
}

test "changes: a store that is not the same says so, and stays what it was" {
    var one: Store = undefined;
    try one.open_memory(gpa, fixtures.small);
    defer one.close(io);
    var other: Store = undefined;
    try other.open_memory(gpa, fixtures.small);
    defer other.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&one, io, &tx);
    const id = try fixtures.create(&tx, io, 5);
    try tx.commit(io);
    try fixtures.begin(&other, io, &tx);
    try testing.expectEqual(id, try fixtures.create(&tx, io, 6));
    try tx.commit(io);

    try fixtures.begin(&one, io, &tx);
    {
        const edit = try tx.write(io, id);
        defer tx.release_edit(edit);
        edit.bytes[100] +%= 1;
    }
    try testing.expectError(error.Corrupted, commit_both(&tx, &other));
    try testing.expectEqual(6, try fixtures.last(&other, io, id));
}

test "changes: more than the caller takes is an error, and the transaction goes on" {
    var store: Store = undefined;
    try store.open_memory(gpa, fixtures.small);
    defer store.close(io);
    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    for (0..10) |index| _ = try fixtures.create(&tx, io, index);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try testing.expectError(error.ChangesTooLong, tx.write_changes(io, gpa, &bytes, 1000));
    bytes.clearRetainingCapacity();
    try testing.expect(try tx.write_changes(io, gpa, &bytes, 100_000));
    try tx.commit(io);
}

test "changes: whatever the bytes are, the store is whole afterwards" {
    var one: Store = undefined;
    try one.open_memory(gpa, fixtures.small);
    defer one.close(io);
    var other: Store = undefined;
    try other.open_memory(gpa, fixtures.small);
    defer other.close(io);
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    for (0..20) |_| {
        var tx: Transaction = undefined;
        try fixtures.begin(&one, io, &tx);
        try change_some(&tx, random, &ids);
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        _ = try tx.write_changes(io, gpa, &bytes, 1 << 24);
        for (0..200) |_| {
            if (bytes.items.len == 0) break;
            const damaged = try gpa.dupe(u8, bytes.items);
            defer gpa.free(damaged);
            damaged[random.uintLessThan(usize, damaged.len)] +%= 1 + random.uintLessThan(u8, 255);
            const cut = random.uintAtMost(usize, damaged.len);
            const len = if (random.boolean()) damaged.len else cut;
            var twin: Transaction = undefined;
            try fixtures.begin(&other, io, &twin);
            defer twin.rollback(io);
            twin.apply_changes(io, damaged[0..len]) catch |err| switch (err) {
                error.Corrupted, error.NoSpaceLeft => {},
                else => return err,
            };
        }
        _ = try commit_both(&tx, &other);
        try expect_same(&one, &other);
    }
}
