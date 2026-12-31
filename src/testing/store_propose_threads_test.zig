//! Many threads that propose commits on top of each other, while one gives the word on them in
//! their order, as somebody does who hears what the other machines of a group have. Now and then
//! none of them counts. Each commit counts one group of pages up.
//! Whoever has an acknowledgement, or has seen a number, finds at least that number ever after, and
//! nobody finds two numbers in a group. With `zig build test-races` the sanitizer looks on.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fixtures = @import("../store/store_fixtures.zig");
const Store = @import("../store/store.zig").Store;
const Transaction = @import("../store/transaction.zig").Transaction;

const io = testing.io;
const gpa = std.heap.smp_allocator; // `testing.allocator` would trace every page buffer.

const groups: u32 = 3;
const group_pages: u32 = 3;
const writers: u32 = 6;
const readers: u32 = 2;
const commits_per_writer: u32 = 150;
/// One in so many words is that nothing counts.
const lost_share: u32 = 40;

const Shared = struct {
    store: Store,
    ids: [groups][group_pages]u32,
    /// The highest number in each group that somebody has seen, or that was acknowledged.
    known: [groups]std.atomic.Value(u64),
    is_done: std.atomic.Value(bool),
    counts: struct {
        commits: std.atomic.Value(u32),
        lost: std.atomic.Value(u32),
        /// Words for more than one commit.
        batches: std.atomic.Value(u32),
    },
    /// Guards the rest.
    mutex: Io.Mutex,
    /// The proposed commits that `judge` is not through with, the oldest first. It may still be
    /// at those whose writers have each proposed the next one.
    waiting: [2 * writers]fixtures.Lsn,
    waiting_count: u32,
    /// Goes up when none of those counts. Whoever has begun before must not propose.
    term: u64,
};

fn write(shared: *Shared, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    assert(seed != 0);
    for (0..commits_per_writer) |_| {
        const group = random.uintLessThan(u32, groups);
        const known = shared.known[group].load(.acquire);
        assert(known <= writers * commits_per_writer);
        shared.mutex.lockUncancelable(io);
        const term = shared.term;
        shared.mutex.unlock(io);
        var tx: Transaction = undefined;
        shared.store.begin_write(&tx, io, .none) catch |err| {
            if (err != error.Failed) return err;
            continue;
        };
        const number = propose(shared, &tx, .{ .group = group, .known = known, .term = term });
        const result = if (number) |_| tx.commit_finish(io) else |err| err;
        result catch |err| {
            tx.rollback(io);
            if (err != error.Failed) return err;
            _ = shared.counts.lost.fetchAdd(1, .monotonic);
            continue;
        };
        _ = shared.known[group].fetchMax(try number, .release);
        _ = shared.counts.commits.fetchAdd(1, .monotonic);
    }
}

fn propose(
    shared: *Shared,
    tx: *Transaction,
    options: struct { group: u32, known: u64, term: u64 },
) !u64 {
    assert(options.group < groups);
    assert(tx.state == .open);
    const ids = &shared.ids[options.group];
    const number = 1 + try fixtures.get(tx, io, ids[0]);
    for (ids) |id| {
        if (try fixtures.get(tx, io, id) != number - 1) return error.TwoCommits;
        try fixtures.put(tx, io, id, number);
    }
    shared.mutex.lockUncancelable(io);
    defer shared.mutex.unlock(io);

    if (options.term != shared.term) return error.Failed;
    if (number <= options.known) return error.LostUpdate;
    try tx.propose(io);
    shared.waiting[shared.waiting_count] = tx.lsn;
    shared.waiting_count += 1;
    return number;
}

/// Gives the word, until there is nobody any more who waits for it.
fn judge(shared: *Shared, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    assert(seed != 0);
    while (!shared.is_done.load(.monotonic)) {
        // As long as it takes to ask the others.
        try io.sleep(.fromMicroseconds(random.uintLessThan(u32, 200)), .awake);
        shared.mutex.lockUncancelable(io);
        const count = random.uintAtMost(u32, shared.waiting_count);
        const lsn = if (count > 0) shared.waiting[count - 1] else 0;
        shared.mutex.unlock(io);
        assert(count <= shared.waiting.len);
        if (count == 0) continue;
        if (random.uintLessThan(u32, lost_share) == 0) {
            take_back(shared);
            continue;
        }
        // Others are proposed meanwhile.
        shared.store.settle(io, lsn) catch |err| {
            take_back(shared); // In any case, for somebody waits.
            if (err != error.Failed) return err;
            continue;
        };
        if (count > 1) _ = shared.counts.batches.fetchAdd(1, .monotonic);
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        shared.waiting_count -= count;
        const rest = shared.waiting[count..][0..shared.waiting_count];
        std.mem.copyForwards(fixtures.Lsn, shared.waiting[0..rest.len], rest);
    }
    assert(shared.waiting_count == 0);
}

fn take_back(shared: *Shared) void {
    shared.mutex.lockUncancelable(io);
    defer shared.mutex.unlock(io);
    assert(shared.waiting_count >= 1);
    shared.term += 1;
    shared.waiting_count = 0;
    shared.store.take_back(io);
    assert(shared.term <= writers * commits_per_writer);
}

fn read(shared: *Shared, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    assert(seed != 0);
    while (!shared.is_done.load(.monotonic)) {
        const group = random.uintLessThan(u32, groups);
        const known = shared.known[group].load(.acquire);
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
        _ = shared.known[group].fetchMax(number, .release);
    }
}

/// Makes what counts durable from time to time, or moves it into the page file.
fn keep(shared: *Shared, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    assert(seed != 0);
    while (!shared.is_done.load(.monotonic)) {
        assert(shared.store.shards.len >= 1);
        try io.sleep(.fromMicroseconds(random.uintLessThan(u32, 1000)), .awake);
        const result = switch (random.uintLessThan(u32, 8)) {
            0 => shared.store.checkpoint(io),
            1, 2, 3 => shared.store.sync(io),
            else => shared.store.write_back_log(io),
        };
        result catch |err| if (err != error.Failed) return err;
    }
}

fn Future(function: anytype) type {
    comptime assert(@typeInfo(@TypeOf(function)) == .@"fn");
    return Io.Future(@typeInfo(@TypeOf(function)).@"fn".return_type.?);
}

fn run(shared: *Shared) !void {
    assert(!shared.is_done.load(.monotonic));
    var tx: Transaction = undefined;
    try shared.store.begin_write(&tx, io, .none);
    for (&shared.ids) |*group| for (group) |*id| {
        id.* = try fixtures.create(&tx, io, 0);
    };
    try tx.commit(io);
    var failure: ?anyerror = null;
    var judging = try io.concurrent(judge, .{ shared, 200 });
    var keeping = try io.concurrent(keep, .{ shared, 300 });
    var writing: [writers]Future(write) = undefined;
    var reading: [readers]Future(read) = undefined;
    for (&writing, 1..) |*future, seed| {
        future.* = try io.concurrent(write, .{ shared, seed });
    }
    for (&reading, 100..) |*future, seed| {
        future.* = try io.concurrent(read, .{ shared, seed });
    }
    for (&writing) |*future| future.await(io) catch |err| {
        failure = err;
    };
    shared.is_done.store(true, .monotonic);
    for (&reading) |*future| future.await(io) catch |err| {
        failure = err;
    };
    judging.await(io) catch |err| {
        failure = err;
    };
    keeping.await(io) catch |err| {
        failure = err;
    };
    if (failure) |err| return err;
}

fn check(shared: *Shared) !void {
    var snapshot = try shared.store.begin_read(io);
    defer snapshot.end(io);

    assert(shared.store.finishing == 0);
    assert(!shared.store.writing);
    var sum: u64 = 0;
    for (&shared.ids, &shared.known) |*group, *known| {
        const number = try fixtures.see(&snapshot, io, group[0]);
        assert(number <= writers * commits_per_writer);
        try testing.expect(number >= known.load(.monotonic));
        for (group) |id| try testing.expectEqual(number, try fixtures.see(&snapshot, io, id));
        sum += number;
    }
    // Nobody was told of a loss that was none.
    try testing.expectEqual(shared.counts.commits.load(.monotonic), sum);
}

test "store threads: commits that others have to agree to" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const shared = try gpa.create(Shared);
    defer gpa.destroy(shared);

    shared.known = @splat(.init(0));
    shared.is_done = .init(false);
    shared.counts = .{ .commits = .init(0), .lost = .init(0), .batches = .init(0) };
    shared.mutex = .init;
    shared.waiting_count = 0;
    shared.term = 0;
    var options = fixtures.small;
    options.sync_policy = .fsync;
    options.is_commit_synced = false;
    options.write_back_bytes = 4 * 1024; // Most of the time somebody writes back.
    try shared.store.open(io, gpa, tmp.dir, fixtures.name, options);
    {
        defer shared.store.close(io);

        try run(shared);
        try check(shared);
        const stats = shared.store.stats;
        errdefer std.log.err("{any} {any}", .{ shared.counts, stats });
        try testing.expect(shared.counts.commits.load(.monotonic) > 100);
        try testing.expect(shared.counts.lost.load(.monotonic) > 0);
        try testing.expect(shared.counts.batches.load(.monotonic) > 0);
        try testing.expect(stats.write_backs > 0);
    }
    try shared.store.open(io, gpa, tmp.dir, fixtures.name, options);
    defer shared.store.close(io);

    try check(shared);
}
