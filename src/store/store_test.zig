//! Contract tests of `store.zig`: what a reader sees, when the log goes, what is left on the disk
//! after `close`, after a process that just stopped, and when files are missing or foreign.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;
const fixtures = @import("store_fixtures.zig");
const Store = fixtures.Store;
const Transaction = @import("transaction.zig").Transaction;

const gpa = testing.allocator;
const io = testing.io;

test "store: a commit is there after close and open, in one file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    const id = try fixtures.create(&tx, io, 7);
    try testing.expectEqual(2, id);
    try testing.expectEqual(7, try fixtures.get(&tx, io, id));
    try tx.commit(io);
    try testing.expect(!fixtures.is_one_file(io, tmp.dir));
    try testing.expectEqual(7, try fixtures.last(&store, io, id));
    store.close(io);
    try testing.expect(fixtures.is_one_file(io, tmp.dir));

    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer store.close(io);

    try testing.expectEqual(7, try fixtures.last(&store, io, id));
    try testing.expect(fixtures.is_one_file(io, tmp.dir)); // Reading needs no log.
}

test "store: opens in the current directory, and in one that was not opened to be read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/here", .{&tmp.sub_path});
    var options = fixtures.small;
    options.sync_policy = .fsync;
    for ([_]Io.Dir{ Io.Dir.cwd(), tmp.dir }, [_][]const u8{ path, "there" }) |dir, name| {
        var store: Store = undefined;
        try store.open(io, gpa, dir, name, options);
        var tx: Transaction = undefined;
        try fixtures.begin(&store, io, &tx);
        const id = try fixtures.create(&tx, io, 7);
        try tx.commit(io);
        store.close(io);

        try store.open(io, gpa, dir, name, options);
        defer store.close(io);

        try testing.expectEqual(7, try fixtures.last(&store, io, id));
    }
}

test "store: a reader keeps its commit while pages change and move to the page file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    var ids: [20]u32 = undefined;
    for (&ids, 0..) |*id, index| id.* = try fixtures.create(&tx, io, index);
    try tx.commit(io);

    var first = try store.begin_read(io);
    for (1..30) |round| {
        try fixtures.begin(&store, io, &tx);
        for (ids, 0..) |id, index| try fixtures.put(&tx, io, id, round * 100 + index);
        try tx.commit(io);
        if (round == 10) {
            var second = try store.begin_read(io);
            defer second.end(io);

            try testing.expectEqual(1005, try fixtures.see(&second, io, ids[5]));
        }
    }
    for (ids, 0..) |id, index| try testing.expectEqual(index, try fixtures.see(&first, io, id));
    try testing.expect(!first.is_newest(io));
    first.end(io);
    try store.checkpoint(io);
    try testing.expectEqual(0, store.versions_count(io));
    try testing.expectEqual(2905, try fixtures.last(&store, io, ids[5]));
    try testing.expect(store.stats.write_backs >= 1);
    try testing.expectEqual(null, store.stats.write_back_error);
}

test "store: tells how many pages came out of the cache" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    var ids: [20]u32 = undefined; // More than the cache has room for.
    for (&ids, 0..) |*id, index| id.* = try fixtures.create(&tx, io, index);
    try tx.commit(io);
    try store.checkpoint(io);
    const written = store.watch(io);
    try testing.expectEqual(1, written.commits);
    try testing.expectEqual(1, written.write_backs);
    try testing.expect(written.pages_written_back >= ids.len);
    store.close(io);

    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer store.close(io);

    const before = store.watch(io);
    try testing.expectEqual(0, before.commits);
    try testing.expectEqual(7, try fixtures.last(&store, io, ids[7]));
    const first = store.watch(io);
    try testing.expectEqual(1, first.cache_misses - before.cache_misses);
    try testing.expectEqual(0, first.cache_hits - before.cache_hits);
    try testing.expectEqual(7, try fixtures.last(&store, io, ids[7]));
    const second = store.watch(io);
    try testing.expectEqual(1, second.cache_hits - before.cache_hits);
    try testing.expectEqual(first.cache_misses, second.cache_misses);
}

test "store: a process that stops loses no commit and keeps nothing that was not one" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.patient());
    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    var ids: [30]u32 = undefined;
    for (&ids, 0..) |*id, index| id.* = try fixtures.create(&tx, io, index); // Spills.
    try tx.commit(io);
    try testing.expect(store.stats.pages_spilled > 0);
    try fixtures.begin(&store, io, &tx);
    for (ids) |id| try fixtures.put(&tx, io, id, 999); // In the log, but rolled back.
    tx.rollback(io);
    try fixtures.begin(&store, io, &tx);
    try fixtures.put(&tx, io, ids[3], 333);
    try tx.commit(io);
    try fixtures.begin(&store, io, &tx);
    for (ids) |id| try fixtures.put(&tx, io, id, 888); // In the log, without an end.
    try stop(&store, &tx);

    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.patient());
    defer store.close(io);

    try testing.expect(fixtures.is_one_file(io, tmp.dir));
    for (ids, 0..) |id, index| {
        const expected: u64 = if (index == 3) 333 else index;
        try testing.expectEqual(expected, try fixtures.last(&store, io, id));
    }
}

/// Ends a store as the end of its process does: nothing is written any more.
fn stop(store: *Store, tx: ?*Transaction) !void {
    assert(store.disk != null);
    assert(store.writing == (tx != null));
    if (tx) |open| {
        assert(open.store == store);
        open.rollback(io); // Writes nothing.
    }
    assert(!store.writing);
    store.disk.?.close(io, gpa);
    store.deinit_memory();
}

test "store: a log that is missing is an error, and one of another store is not touched" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.patient());
    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    const id = try fixtures.create(&tx, io, 1);
    try tx.commit(io);
    try stop(&store, null);

    // Without its log the page file knows that something is missing.
    try tmp.dir.rename(fixtures.log_name, tmp.dir, "kept", io);
    const again = store.open(io, gpa, tmp.dir, fixtures.name, fixtures.patient());
    try testing.expectError(error.LogMissing, again);
    try tmp.dir.rename("kept", tmp.dir, fixtures.log_name, io);

    // Another store takes the place of the page file. The log is not its own.
    try tmp.dir.rename(fixtures.name, tmp.dir, "first.db", io);
    var options = fixtures.patient();
    options.log_start_lsn = 500; // Before the log that is there.
    try store.open(io, gpa, tmp.dir, fixtures.name, options);
    try fixtures.begin(&store, io, &tx);
    _ = try fixtures.create(&tx, io, 2);
    try tx.commit(io);
    store.close(io);
    try tmp.dir.access(io, fixtures.log_name ++ "-set-aside-1", .{});

    // So nothing is lost: with its own files back, the first one has its commit.
    try tmp.dir.rename("first.db", tmp.dir, fixtures.name, io);
    try tmp.dir.rename(fixtures.log_name ++ "-set-aside-1", tmp.dir, fixtures.log_name, io);
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.patient());
    defer store.close(io);

    try testing.expectEqual(1, try fixtures.last(&store, io, id));
}

test "store: files that are none are refused and left alone, an empty one is a new store" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    var options = fixtures.small;
    options.create = false;
    try testing.expectError(
        error.FileNotFound,
        store.open(io, gpa, tmp.dir, fixtures.name, options),
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not a store" });
    const notes = store.open(io, gpa, tmp.dir, "notes.txt", fixtures.small);
    try testing.expectError(error.Corrupted, notes);
    var buffer: [64]u8 = undefined;
    const kept = try tmp.dir.readFile(io, "notes.txt", &buffer);
    try testing.expectEqualStrings("not a store", kept);

    try tmp.dir.writeFile(io, .{ .sub_path = fixtures.name, .data = "" });
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    var second: Store = undefined;
    const taken = second.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    try testing.expectError(error.WouldBlock, taken);
    store.close(io);
    options.page_size = 4096; // Only for a new store.
    try store.open(io, gpa, tmp.dir, fixtures.name, options);
    defer store.close(io);

    try testing.expectEqual(512, store.page_size);
}

test "store: in memory all is the same, and versions that nobody sees go" {
    var store: Store = undefined;
    try store.open_memory(gpa, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    var ids: [40]u32 = undefined;
    for (&ids, 0..) |*id, index| id.* = try fixtures.create(&tx, io, index);
    try tx.commit(io);
    var snapshot = try store.begin_read(io);
    for (1..5) |round| {
        try fixtures.begin(&store, io, &tx);
        for (ids) |id| try fixtures.put(&tx, io, id, round);
        if (round == 4) tx.rollback(io) else try tx.commit(io);
    }
    for (ids, 0..) |id, index| {
        try testing.expectEqual(index, try fixtures.see(&snapshot, io, id));
        try testing.expectEqual(3, try fixtures.last(&store, io, id));
    }
    // The pages of the snapshot, the newest ones, and the meta page.
    try testing.expectEqual(2 * ids.len + 1, store.versions_count(io));
    snapshot.end(io);
    try testing.expectError(error.Corrupted, fixtures.last(&store, io, 4000));
}

test "store: the turn to write goes to who waits, and waiting ends at the timeout" {
    var store: Store = undefined;
    try store.open_memory(gpa, fixtures.small);
    defer store.close(io);

    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    var other: Transaction = undefined;
    const brief: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } };
    try testing.expectError(error.Timeout, store.begin_write(&other, io, brief));

    const Waiter = struct {
        fn run(waiting: *Store, value: u64) !u32 {
            var mine: Transaction = undefined;
            try waiting.begin_write(&mine, io, .none);
            errdefer mine.rollback(io);
            const id = try fixtures.create(&mine, io, value);
            try mine.commit(io);
            return id;
        }
    };
    var futures: [4]Io.Future(@typeInfo(@TypeOf(Waiter.run)).@"fn".return_type.?) = undefined;
    for (&futures, 0..) |*future, value| {
        future.* = try io.concurrent(Waiter.run, .{ &store, value });
    }
    tx.rollback(io);
    for (&futures, 0..) |*future, value| {
        const id = try future.await(io);
        try testing.expectEqual(value, try fixtures.last(&store, io, id));
    }
    try testing.expectEqual(4, store.stats.commits);
    try testing.expect(!store.writing);
}
