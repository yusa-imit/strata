//! Contract tests of commits that somebody else has to agree to (ADR-0007 section 5): `propose`
//! gives the turn away, `Store.settle` says that commits count, `Store.take_back` that they do not.
//! What a power cut leaves is the business of `testing/store_propose_power_test.zig`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;
const FaultIo = @import("../testing/fault_io.zig").FaultIo;
const fixtures = @import("store_fixtures.zig");
const Store = fixtures.Store;
const Transaction = fixtures.Transaction;

const gpa = testing.allocator;
const io = testing.io;

/// A store as each machine of a group has it, with one page that says 0.
const Fixture = struct {
    tmp: testing.TmpDir,
    fio: FaultIo,
    /// Others than this thread can only wait with the real `Io`.
    is_shared: bool,
    options: fixtures.Options,
    store: Store,
    id: u32,

    fn init(self: *Fixture, is_shared: bool) !void {
        self.is_shared = is_shared;
        self.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        self.fio.init(io, .{ .write = .none, .read = .none, .after_calls = 0 });
        self.options = fixtures.patient();
        self.options.is_commit_synced = false;
        self.options.sync_policy = .fsync;
        try self.store.open(self.over(), gpa, self.tmp.dir, fixtures.name, self.options);
        errdefer self.store.close(self.over());

        var tx: Transaction = undefined;
        try fixtures.begin(&self.store, self.over(), &tx);
        self.id = try fixtures.create(&tx, self.over(), 0);
        try tx.commit(self.over());
        assert(self.store.proposals == .none);
        assert(self.store.snapshots.next == self.store.committed);
    }

    fn deinit(self: *Fixture) void {
        assert(!self.store.writing);
        assert(self.store.finishing == 0);
        self.store.close(self.over());
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn over(self: *Fixture) Io {
        assert(self.fio.plan.read == .none);
        return if (self.is_shared) io else self.fio.io();
    }

    /// Counts the page up in `tx`, and proposes that.
    fn propose(self: *Fixture, tx: *Transaction) !void {
        assert(!self.store.writing);
        try fixtures.begin(&self.store, self.over(), tx);
        errdefer tx.rollback(self.over());
        const value = try fixtures.get(tx, self.over(), self.id);
        try fixtures.put(tx, self.over(), self.id, value + 1);
        try tx.propose(self.over());
        assert(tx.state == .started);
        assert(tx.lsn == self.store.committed);
    }

    fn seen(self: *Fixture) !u64 {
        assert(self.id >= fixtures.page_id_first);
        assert(self.store.snapshots.next >= 1);
        return fixtures.last(&self.store, self.over(), self.id);
    }

    /// The process ends without a word, and another one opens the store.
    fn restart(self: *Fixture) !void {
        assert(!self.store.writing);
        assert(self.store.finishing == 0);
        self.store.disk.?.close(self.over(), gpa);
        self.store.deinit_memory();
        try self.store.open(self.over(), gpa, self.tmp.dir, fixtures.name, self.options);
    }

    fn log_length(self: *Fixture) u64 {
        assert(self.store.disk != null);
        assert(self.store.disk.?.log != null);
        return self.store.disk.?.log_length();
    }
};

test "propose: the next transactions build on it, and it is in the log only once it counts" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const over = fixture.over();

    var transactions: [3]Transaction = undefined;
    const length = fixture.log_length();
    for (&transactions) |*tx| try fixture.propose(tx);
    try testing.expectEqual(length, fixture.log_length());
    try testing.expectEqual(0, try fixture.seen());
    try fixture.store.sync(over); // Of what counts.
    try testing.expectEqual(0, try fixture.seen());

    try fixture.store.settle(over, transactions[1].lsn);
    try testing.expectEqual(2, try fixture.seen()); // Before those who wait have woken up.
    try testing.expect(fixture.log_length() > length);
    try testing.expectEqual(.open, fixture.store.proposals);
    try transactions[1].commit_finish(over);
    try transactions[0].commit_finish(over);
    try fixture.store.settle(over, transactions[2].lsn);
    try testing.expectEqual(.none, fixture.store.proposals);
    try transactions[2].commit_finish(over);
    try testing.expectEqual(3, try fixture.seen());
    try testing.expectEqual(2, fixture.store.versions_count(over)); // Of the page and of page 1.

    // An ordinary commit goes on behind them, and all is there for the next process.
    var tx: Transaction = undefined;
    try fixtures.begin(&fixture.store, over, &tx);
    try fixtures.put(&tx, over, fixture.id, 10);
    try tx.commit(over);
    try fixture.propose(&tx);
    try fixture.store.settle(over, tx.lsn);
    try tx.commit_finish(over);
    try fixture.restart();
    try testing.expectEqual(11, try fixture.seen());
}

test "propose: what does not count takes all with it that builds on it" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const over = fixture.over();

    var transactions: [3]Transaction = undefined;
    for (&transactions) |*tx| try fixture.propose(tx);
    var open: Transaction = undefined;
    try fixtures.begin(&fixture.store, over, &open);
    try testing.expectEqual(3, try fixtures.get(&open, over, fixture.id));
    try fixture.store.settle(over, transactions[0].lsn);
    fixture.store.take_back(over);
    try transactions[0].commit_finish(over);
    for (transactions[1..]) |*tx| {
        try testing.expectError(error.Failed, tx.commit_finish(over));
        tx.rollback(over);
    }
    // This one had the turn meanwhile. Nobody can say any more that it counts.
    try testing.expectError(error.Failed, open.await_base(over));
    open.rollback(over);
    try fixtures.begin(&fixture.store, over, &open);
    try testing.expectEqual(1, try fixtures.get(&open, over, fixture.id));
    try fixtures.put(&open, over, fixture.id, 5);
    try open.propose(over);
    try fixture.store.settle(over, open.lsn);
    try open.commit_finish(over);
    try testing.expectEqual(5, try fixture.seen());
    try fixture.restart();
    try testing.expectEqual(5, try fixture.seen());
}

test "propose: an ordinary commit counts, whatever becomes of those on top of it" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const over = fixture.over();
    var tx: Transaction = undefined;
    try fixtures.begin(&fixture.store, over, &tx);
    try fixtures.put(&tx, over, fixture.id, 1);
    try tx.commit_start(over);
    try testing.expectEqual(0, try fixture.seen());
    var proposed: Transaction = undefined;
    try fixture.propose(&proposed);
    // It has waited for the disk in place of the one who has made the commit.
    try testing.expectEqual(1, try fixture.seen());

    fixture.store.take_back(over);
    try tx.commit_finish(over);
    try testing.expectError(error.Failed, proposed.commit_finish(over));
    proposed.rollback(over);
    try testing.expectEqual(1, try fixture.seen());
    try fixture.restart();
    try testing.expectEqual(1, try fixture.seen());
}

test "propose: one that there is no memory for leaves nothing behind those before it" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const over = fixture.over();
    var first: Transaction = undefined;
    try fixture.propose(&first);
    const held_end = fixture.store.disk.?.held.end().?;

    var tx: Transaction = undefined;
    for (0..20) |allocations| {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = allocations });
        fixture.store.gpa = failing.allocator();
        defer fixture.store.gpa = gpa;
        fixture.propose(&tx) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(held_end, fixture.store.disk.?.held.end().?);
            continue;
        };
        assert(allocations >= 2); // It has some to do, but not that many.
        break;
    } else return error.TestUnexpectedResult;
    try fixture.store.settle(over, tx.lsn);
    try first.commit_finish(over);
    try tx.commit_finish(over);
    try testing.expectEqual(2, try fixture.seen());
    try fixture.restart();
    try testing.expectEqual(2, try fixture.seen());
}

test "propose: one that is proposed on top of what was taken back is lost too" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const over = fixture.over();

    var first: Transaction = undefined;
    var second: Transaction = undefined;
    for ([_]enum { propose, commit }{ .propose, .commit }) |how| {
        try fixture.propose(&first);
        try fixtures.begin(&fixture.store, over, &second);
        try fixtures.put(&second, over, fixture.id, 100);
        fixture.store.take_back(over);
        switch (how) {
            .propose => {
                try second.propose(over);
                try testing.expectError(error.Failed, second.commit_finish(over));
            },
            .commit => try testing.expectError(error.Failed, second.commit(over)),
        }
        second.rollback(over);
        try testing.expectError(error.Failed, first.commit_finish(over));
        first.rollback(over);
        try testing.expectEqual(0, try fixture.seen());
    }
    fixture.store.take_back(over); // The last one is told of still, for nobody has written since.
    try fixture.propose(&first);
    try fixture.store.settle(over, first.lsn);
    fixture.store.take_back(over); // There is nothing.
    try first.commit_finish(over);
    try testing.expectEqual(1, try fixture.seen());
}

test "propose: pages that the cache has lost are read from what is held, and then from the log" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const over = fixture.over();
    const count = fixtures.small.cache_pages_max * 3;

    // Each of them has its pages in memory, but the cache has no room for those of all.
    var ids: [count]u32 = undefined;
    var transactions: [count / 4]Transaction = undefined;
    for (&transactions, 0..) |*tx, number| {
        try fixtures.begin(&fixture.store, over, tx);
        for (ids[4 * number ..][0..4], 4 * number..) |*id, value| {
            id.* = try fixtures.create(tx, over, value);
        }
        try tx.propose(over);
    }
    const length = fixture.log_length();
    for (0..2) |_| {
        var tx: Transaction = undefined;
        try fixtures.begin(&fixture.store, over, &tx);
        for (ids, 0..) |id, value| {
            try testing.expectEqual(value, try fixtures.get(&tx, over, id));
        }
        tx.rollback(over);
        if (fixture.store.proposals == .none) break;
        try testing.expectEqual(length, fixture.log_length());
        try fixture.store.settle(over, transactions[transactions.len - 1].lsn);
        try testing.expect(fixture.store.disk.?.held.end() == null);
    }
    for (&transactions) |*tx| try tx.commit_finish(over);
    try fixture.store.checkpoint(over);
    for (ids, 0..) |id, value| {
        try testing.expectEqual(value, try fixtures.last(&fixture.store, over, id));
    }
}

/// Somebody who says after a while what has become of the commits.
const Judge = struct {
    fn run(store: *Store, over: Io, lsn: fixtures.Lsn, counts: bool) !void {
        assert(lsn >= 1);
        try over.sleep(.fromMilliseconds(5), .awake);
        assert(store.proposals == .open);
        if (counts) try store.settle(over, lsn) else store.take_back(over);
    }
};

test "propose: a large transaction waits before it puts pages into the log" {
    var fixture: Fixture = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    const over = fixture.over();
    const count = fixtures.small.transaction_pages_max + 2;

    for ([_]bool{ true, false }) |counts| {
        const before = try fixture.seen();
        var first: Transaction = undefined;
        try fixture.propose(&first);
        var judge = try io.concurrent(Judge.run, .{ &fixture.store, over, first.lsn, counts });
        defer judge.cancel(io) catch {};
        var second: Transaction = undefined;
        try fixtures.begin(&fixture.store, over, &second);
        const result = for (0..count) |value| {
            _ = fixtures.create(&second, over, value) catch |err| break err;
        } else {};
        try judge.await(io);
        if (counts) {
            try result;
            try second.propose(over);
            try fixture.store.settle(over, second.lsn);
            try second.commit_finish(over);
            try first.commit_finish(over);
        } else {
            try testing.expectError(error.Failed, result);
            second.rollback(over);
            try testing.expectError(error.Failed, first.commit_finish(over));
            first.rollback(over);
        }
        try testing.expectEqual(before + @intFromBool(counts), try fixture.seen());
    }
}

test "propose: what is in the log ahead of it need not be held" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const over = fixture.over();
    const store = &fixture.store;
    comptime assert(fixtures.small.transaction_pages_max > 4);

    for ([_]bool{ false, true, true }, 1..) |is_agreed, value| {
        var tx: Transaction = undefined;
        try fixtures.begin(store, over, &tx);
        for (0..3) |_| _ = try fixtures.create(&tx, over, value);
        try tx.log_ahead(over, 4); // There are not that many.
        try testing.expectEqual(0, tx.first_lsn);
        try tx.log_ahead(over, 3);
        const end = store.disk.?.log.?.writer.next_lsn;
        try testing.expect(end > tx.first_lsn + 3 * store.page_size);
        try fixtures.put(&tx, over, fixture.id, value);
        try testing.expect(!tx.has_lost_base(over));
        try tx.propose(over);
        // The page that has changed since, and page 1.
        const held = tx.lsn - end;
        try testing.expect(held > 2 * store.page_size);
        try testing.expect(held < 3 * store.page_size);

        if (is_agreed) try store.settle(over, tx.lsn) else store.take_back(over);
        if (is_agreed) {
            try tx.commit_finish(over);
        } else {
            try testing.expectError(error.Failed, tx.commit_finish(over));
            tx.rollback(over);
        }
        try testing.expectEqual(if (is_agreed) value else 0, try fixture.seen());
        try fixture.restart();
        try testing.expectEqual(if (is_agreed) value else 0, try fixture.seen());
    }

    // Without waiting for a word, it finds out that there is nothing to build on.
    var first: Transaction = undefined;
    try fixture.propose(&first);
    var tx: Transaction = undefined;
    try fixtures.begin(store, over, &tx);
    _ = try fixtures.create(&tx, over, 9);
    store.take_back(over);
    try testing.expect(tx.has_lost_base(over));
    try testing.expectError(error.Failed, tx.log_ahead(over, 1));
    try testing.expectError(error.Failed, tx.propose(over));
    tx.rollback(over);
    try testing.expectError(error.Failed, first.commit_finish(over));
    first.rollback(over);
}

test "propose: whoever must not go on without the last commit waits for the word on it" {
    var fixture: Fixture = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    const over = fixture.over();

    for ([_]bool{ true, false }) |counts| {
        const before = try fixture.seen();
        var tx: Transaction = undefined;
        try fixture.propose(&tx);
        var judge = try io.concurrent(Judge.run, .{ &fixture.store, over, tx.lsn, counts });
        defer judge.cancel(io) catch {};
        if (counts) {
            var last = try fixture.store.begin_read_last(over);
            defer last.end(over);
            try testing.expectEqual(before + 1, try fixtures.see(&last, over, fixture.id));
            try tx.commit_finish(over);
            continue;
        }
        try testing.expectError(error.Failed, fixture.store.begin_read_last(over));
        try testing.expectError(error.Failed, tx.commit_finish(over));
        tx.rollback(over);
        try testing.expectEqual(before, try fixture.seen());
    }
    // Also one that writes everything back.
    var tx: Transaction = undefined;
    try fixture.propose(&tx);
    var judge = try io.concurrent(Judge.run, .{ &fixture.store, over, tx.lsn, true });
    defer judge.cancel(io) catch {};
    try fixture.store.checkpoint(over);
    try tx.commit_finish(over);
    try testing.expectEqual(0, fixture.store.versions_count(over));
}

test "propose: a disk that refuses what counts is the end, and not of what was there" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const over = fixture.over();

    var tx: Transaction = undefined;
    try fixture.propose(&tx);
    try fixture.store.settle(over, tx.lsn);
    try tx.commit_finish(over);
    try fixture.propose(&tx);
    const calls = fixture.fio.write_calls;
    fixture.fio.plan = .{ .write = .zero, .read = .none, .after_calls = calls };
    try testing.expect(std.meta.isError(fixture.store.settle(over, tx.lsn)));
    fixture.fio.plan = .{ .write = .none, .read = .none, .after_calls = 0 };
    fixture.store.take_back(over);
    try testing.expectError(error.Failed, tx.commit_finish(over));
    tx.rollback(over);
    try testing.expectEqual(1, try fixture.seen());
    // The others have a commit that this store does not have, so it must not go on.
    try testing.expectError(error.Failed, fixture.store.begin_write(&tx, over, .none));
    try fixture.restart();
    try testing.expectEqual(1, try fixture.seen());
    try fixture.propose(&tx);
    try fixture.store.settle(over, tx.lsn);
    try tx.commit_finish(over);
    try testing.expectEqual(2, try fixture.seen());
}

test "propose: a store that is closed forgets what was not settled" {
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    const over = fixture.over();

    var tx: Transaction = undefined;
    try fixture.propose(&tx);
    fixture.store.take_back(over);
    try testing.expectError(error.Failed, tx.commit_finish(over));
    tx.rollback(over);
    fixture.store.close(over);
    try testing.expect(fixtures.is_one_file(over, fixture.tmp.dir));
    try fixture.store.open(over, gpa, fixture.tmp.dir, fixtures.name, fixture.options);
    try testing.expectEqual(0, try fixture.seen());
}

test "propose: in memory it is the same" {
    var store: Store = undefined;
    try store.open_memory(gpa, fixtures.small);
    defer store.close(io);

    var first: Transaction = undefined;
    var second: Transaction = undefined;
    try fixtures.begin(&store, io, &first);
    const id = try fixtures.create(&first, io, 1);
    try first.commit(io);
    for ([_]bool{ true, false }) |counts| {
        try fixtures.begin(&store, io, &first);
        try fixtures.put(&first, io, id, 2);
        try first.propose(io);
        try fixtures.begin(&store, io, &second);
        try testing.expectEqual(2, try fixtures.get(&second, io, id));
        try fixtures.put(&second, io, id, 3);
        try second.propose(io);
        try store.settle(io, first.lsn);
        try first.commit_finish(io);
        try testing.expectEqual(2, try fixtures.last(&store, io, id));
        if (counts) {
            try store.settle(io, second.lsn);
            try second.commit_finish(io);
        } else {
            store.take_back(io);
            try testing.expectError(error.Failed, second.commit_finish(io));
            second.rollback(io);
        }
        const wanted: u64 = if (counts) 3 else 2;
        try testing.expectEqual(wanted, try fixtures.last(&store, io, id));
    }
}
