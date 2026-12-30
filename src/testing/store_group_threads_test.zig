//! Many threads that commit at the same time, on a disk whose syncs fail now and then. Each commit
//! counts one group of pages up. Whoever has an acknowledgement finds at least that number ever
//! after, no matter whose sync it was, and whose failed; nobody finds two numbers in a group.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fixtures = @import("../store/store_fixtures.zig");
const Store = @import("../store/store.zig").Store;
const Transaction = @import("../store/transaction.zig").Transaction;

const real = testing.io;
const gpa = std.heap.smp_allocator; // `testing.allocator` would trace every page buffer.

const groups: u32 = 3;
const group_pages: u32 = 5;
const writers: u32 = 6;
const readers: u32 = 3;
const commits_per_writer: u32 = 150;
/// One in so many syncs fails, and one takes a while.
const failing_share: u32 = 40;
const slow_share: u32 = 5;

const Shared = struct {
    store: Store,
    ids: [groups][group_pages]u32,
    /// The highest number in each group that has been acknowledged.
    acknowledged: [groups]std.atomic.Value(u64),
    is_done: std.atomic.Value(bool),
    commits: std.atomic.Value(u32),
    failures: std.atomic.Value(u32),
};

/// Counts syncs for all threads, and says which ones fail. Global, for `Io` has no place for it.
var syncs: std.atomic.Value(u32) = .init(0);
var is_failing: std.atomic.Value(bool) = .init(false);

fn sync_file(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
    const count = syncs.fetchAdd(1, .monotonic);
    assert(real.vtable.fileSync != sync_file);
    assert(real.userdata == userdata);
    if (is_failing.load(.monotonic) and count % failing_share == 0) return error.InputOutput;
    // So that much else happens meanwhile.
    if (count % slow_share == 0) real.sleep(.fromMicroseconds(500), .awake) catch {};
    return real.vtable.fileSync(userdata, file);
}

fn write(shared: *Shared, io: Io, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    assert(seed != 0);
    for (0..commits_per_writer) |_| {
        const group = random.uintLessThan(u32, groups);
        const known = shared.acknowledged[group].load(.acquire);
        assert(known <= writers * commits_per_writer);
        var tx: Transaction = undefined;
        shared.store.begin_write(&tx, io, .none) catch |err| {
            // As long as somebody reads an older commit, or because the repair has failed too.
            if (err != error.Failed and err != error.InputOutput) return err;
            try io.sleep(.fromMicroseconds(200), .awake);
            continue;
        };
        const number = change(shared, io, &tx, group, known) catch |err| {
            tx.rollback(io);
            if (err == error.Failed or err == error.InputOutput) continue;
            return err;
        };
        if (random.uintLessThan(u32, 8) == 0) {
            const result = tx.await_base(io);
            tx.rollback(io);
            result catch continue;
            // What it has read is durable.
            _ = shared.acknowledged[group].fetchMax(number - 1, .release);
            continue;
        }
        tx.commit(io) catch |err| {
            tx.rollback(io);
            if (err != error.Failed and err != error.InputOutput) return err;
            _ = shared.failures.fetchAdd(1, .monotonic);
            continue;
        };
        _ = shared.acknowledged[group].fetchMax(number, .release);
        _ = shared.commits.fetchAdd(1, .monotonic);
    }
}

fn change(shared: *Shared, io: Io, tx: *Transaction, group: u32, known: u64) !u64 {
    assert(group < groups);
    assert(tx.state == .open);
    const number = 1 + try fixtures.get(tx, io, shared.ids[group][0]);
    if (number <= known) return error.LostUpdate;
    for (&shared.ids[group]) |id| {
        if (try fixtures.get(tx, io, id) != number - 1) return error.TwoCommits;
        try fixtures.put(tx, io, id, number);
    }
    return number;
}

fn read(shared: *Shared, io: Io, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    assert(seed != 0);
    while (!shared.is_done.load(.monotonic)) {
        const group = random.uintLessThan(u32, groups);
        const known = shared.acknowledged[group].load(.acquire);
        assert(known <= writers * commits_per_writer);
        const is_last = random.uintLessThan(u32, 4) == 0;
        const store = &shared.store;
        const begun = if (is_last) store.begin_read_last(io) else store.begin_read(io);
        var snapshot = begun catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer snapshot.end(io);

        const number = try fixtures.see(&snapshot, io, shared.ids[group][0]);
        if (number < known) return error.BackInTime;
        for (&shared.ids[group]) |id| {
            if (try fixtures.see(&snapshot, io, id) != number) return error.TwoCommits;
        }
        // Whatever a reader sees stays, for it is durable.
        _ = shared.acknowledged[group].fetchMax(number, .release);
    }
}

fn run(shared: *Shared, io: Io) !void {
    assert(!shared.is_done.load(.monotonic));
    assert(!is_failing.load(.monotonic));
    var tx: Transaction = undefined;
    try shared.store.begin_write(&tx, io, .none);
    for (&shared.ids) |*group| for (group) |*id| {
        id.* = try fixtures.create(&tx, io, 0);
    };
    try tx.commit(io);
    is_failing.store(true, .monotonic);
    defer is_failing.store(false, .monotonic);
    const Result = @typeInfo(@TypeOf(write)).@"fn".return_type.?;
    const ReadResult = @typeInfo(@TypeOf(read)).@"fn".return_type.?;
    var writing: [writers]Io.Future(Result) = undefined;
    var reading: [readers]Io.Future(ReadResult) = undefined;
    for (&writing, 1..) |*future, seed| {
        future.* = try io.concurrent(write, .{ shared, io, seed });
    }
    for (&reading, 100..) |*future, seed| {
        future.* = try io.concurrent(read, .{ shared, io, seed });
    }
    var failure: ?anyerror = null;
    for (&writing) |*future| future.await(io) catch |err| {
        failure = err;
    };
    shared.is_done.store(true, .monotonic);
    for (&reading) |*future| future.await(io) catch |err| {
        failure = err;
    };
    if (failure) |err| return err;
}

fn check(shared: *Shared, io: Io) !void {
    var snapshot = try shared.store.begin_read(io);
    defer snapshot.end(io);

    assert(shared.store.finishing == 0);
    assert(!shared.store.writing);
    for (&shared.ids, &shared.acknowledged) |*group, *acknowledged| {
        const number = try fixtures.see(&snapshot, io, group[0]);
        try testing.expect(number >= acknowledged.load(.monotonic));
        for (group) |id| try testing.expectEqual(number, try fixtures.see(&snapshot, io, id));
    }
}

test "store threads: commits that wait together, while syncs fail" {
    var vtable = real.vtable.*;
    vtable.fileSync = sync_file;
    const io: Io = .{ .userdata = real.userdata, .vtable = &vtable };
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const shared = try gpa.create(Shared);
    defer gpa.destroy(shared);

    shared.acknowledged = @splat(.init(0));
    shared.is_done = .init(false);
    shared.commits = .init(0);
    shared.failures = .init(0);
    var options = fixtures.small;
    options.sync_policy = .fsync;
    options.write_back_bytes = 4 * 1024; // Most of the time somebody writes back.
    try shared.store.open(io, gpa, tmp.dir, fixtures.name, options);
    {
        defer shared.store.close(io);

        try run(shared, io);
        try check(shared, io);
        try testing.expect(shared.commits.load(.monotonic) > 100);
        try testing.expect(shared.failures.load(.monotonic) > 0);
        const stats = shared.store.stats;
        try testing.expect(stats.repairs > 0);
        try testing.expect(stats.write_backs > stats.repairs);
    }
    try shared.store.open(io, gpa, tmp.dir, fixtures.name, options);
    defer shared.store.close(io);

    try check(shared, io);
}
