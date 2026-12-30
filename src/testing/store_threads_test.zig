//! Many threads on one store: every commit gives a number to a whole group of pages, readers must
//! always find one number in all pages of a group, and never an older one than they have seen.
//! Meanwhile the cache is far too small, transactions spill, and the log is written back all the
//! time, so that every kind of read happens beside every kind of write.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fixtures = @import("../store/store_fixtures.zig");
const Store = @import("../store/store.zig").Store;
const Transaction = @import("../store/transaction.zig").Transaction;

const io = testing.io;
const gpa = std.heap.smp_allocator; // `testing.allocator` would trace every page buffer.

const groups: u32 = 4;
const group_pages: u32 = 12;
const writers: u32 = 3;
const readers: u32 = 5;
const commits_per_writer: u32 = 60;

const Shared = struct {
    store: Store,
    ids: [groups][group_pages]u32,
    /// The number of commits in each group, changed by whoever has the turn.
    numbers: [groups]std.atomic.Value(u64),
    is_done: std.atomic.Value(bool),
    /// Those who have read at least once. The writers wait for them, or they could be through
    /// before anybody has begun.
    begun_count: std.atomic.Value(u32) = .init(0),
};

fn write(shared: *Shared, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    assert(seed != 0);
    for (0..commits_per_writer) |_| {
        const group = random.uintLessThan(u32, groups);
        var tx: Transaction = undefined;
        try shared.store.begin_write(&tx, io, .none);
        errdefer tx.rollback(io);

        const number = shared.numbers[group].load(.monotonic) + 1;
        assert(number <= writers * commits_per_writer);
        for (&shared.ids[group]) |id| {
            const before = try fixtures.get(&tx, io, id);
            if (before != number - 1) return error.LostUpdate;
            try fixtures.put(&tx, io, id, number);
        }
        if (random.uintLessThan(u32, 5) == 0) {
            tx.rollback(io);
            continue;
        }
        shared.numbers[group].store(number, .monotonic); // Before anybody else has the turn.
        try tx.commit(io);
    }
}

fn read(shared: *Shared, seed: u64) !u64 {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    assert(seed != 0);
    var seen: [groups]u64 = @splat(0);
    var count: u64 = 0;
    errdefer if (count == 0) assert(shared.begun_count.fetchAdd(1, .release) < readers);
    while (!shared.is_done.load(.monotonic)) {
        var snapshot = try shared.store.begin_read(io);
        defer snapshot.end(io);

        const group = random.uintLessThan(u32, groups);
        const number = try fixtures.see(&snapshot, io, shared.ids[group][0]);
        if (number < seen[group]) return error.BackInTime;
        seen[group] = number;
        for (0..2) |_| { // A snapshot is the same however long one looks.
            for (&shared.ids[group]) |id| {
                if (try fixtures.see(&snapshot, io, id) != number) return error.TwoCommits;
            }
        }
        count += 1;
        if (count == 1) _ = shared.begun_count.fetchAdd(1, .release);
    }
    assert(count <= std.math.maxInt(u64));
    return count;
}

fn run(shared: *Shared) !void {
    assert(!shared.is_done.load(.monotonic));
    assert(!shared.store.writing);
    var tx: Transaction = undefined;
    try shared.store.begin_write(&tx, io, .none);
    for (&shared.ids) |*group| for (group) |*id| {
        id.* = try fixtures.create(&tx, io, 0);
    };
    try tx.commit(io);
    var reading: [readers]Io.Future(@typeInfo(@TypeOf(read)).@"fn".return_type.?) = undefined;
    for (&reading, 1..) |*future, seed| future.* = try io.concurrent(read, .{ shared, seed });
    while (shared.begun_count.load(.acquire) < readers) {
        try io.sleep(.fromMicroseconds(100), .awake);
    }
    var writing: [writers]Io.Future(@typeInfo(@TypeOf(write)).@"fn".return_type.?) = undefined;
    for (&writing, 100..) |*future, seed| future.* = try io.concurrent(write, .{ shared, seed });
    var failure: ?anyerror = null;
    for (&writing) |*future| future.await(io) catch |err| {
        failure = err;
    };
    shared.is_done.store(true, .monotonic);
    var reads: u64 = 0;
    for (&reading) |*future| {
        if (future.await(io)) |count| reads += count else |err| failure = err;
    }
    if (failure) |err| return err;
    try testing.expect(reads > 0);
    for (&shared.ids, &shared.numbers) |*group, *number| for (group) |id| {
        const expected = number.load(.monotonic);
        try testing.expectEqual(expected, try fixtures.last(&shared.store, io, id));
    };
}

test "store threads: readers see whole commits while others write, on a disk" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const shared = try gpa.create(Shared);
    defer gpa.destroy(shared);

    shared.numbers = @splat(.init(0));
    shared.begun_count = .init(0);
    shared.is_done = .init(false);
    try shared.store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    defer shared.store.close(io);

    try run(shared);
    try testing.expect(shared.store.stats.write_backs > 0);
    try testing.expect(shared.store.stats.pages_spilled > 0);
    try testing.expectEqual(null, shared.store.stats.write_back_error);
}

/// Syncs again and again. Whatever had been committed before is then no part of what is pending.
/// Writes back as well.
fn sync(shared: *Shared) !u64 {
    var count: u64 = 0;
    while (!shared.is_done.load(.monotonic)) : (count += 1) {
        try shared.store.sync(io);
        if (shared.store.is_write_back_due()) shared.store.write_back_log(io);
    }
    assert(count <= std.math.maxInt(u64));
    assert(shared.store.on_disk() != null);
    return count;
}

test "store threads: one syncs and writes back while others commit without a sync" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const shared = try gpa.create(Shared);
    defer gpa.destroy(shared);

    shared.numbers = @splat(.init(0));
    shared.begun_count = .init(0);
    shared.is_done = .init(false);
    var options = fixtures.small;
    options.sync_policy = .fsync;
    options.is_commit_synced = false;
    options.write_back_by = .caller;
    try shared.store.open(io, gpa, tmp.dir, fixtures.name, options);
    defer shared.store.close(io);

    var syncing = try io.concurrent(sync, .{shared});
    const result = run(shared);
    shared.is_done.store(true, .monotonic);
    try testing.expect(try syncing.await(io) > 0);
    try result;
    try testing.expect(shared.store.stats.write_backs > 0);
    try testing.expectEqual(null, shared.store.stats.write_back_error);
}

test "store threads: readers see whole commits while others write, in memory" {
    const shared = try gpa.create(Shared);
    defer gpa.destroy(shared);

    shared.numbers = @splat(.init(0));
    shared.begun_count = .init(0);
    shared.is_done = .init(false);
    try shared.store.open_memory(gpa, fixtures.small);
    defer shared.store.close(io);

    try run(shared);
    // Nobody reads any more, but the versions the last readers held back are still there: at most
    // one for each reader and page.
    const pages = groups * group_pages + 1;
    try testing.expect(shared.store.versions_count(io) <= (readers + 1) * pages);
}
