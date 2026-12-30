//! Contract tests of commits that overlap (ADR-0006 section 6): `commit_start` gives the turn away
//! before the disk has the commit, and one sync in a `commit_finish` does for all of them.
//! What a power cut leaves of them is the business of `testing/store_group_power_test.zig`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;
const FaultIo = @import("../testing/fault_io.zig").FaultIo;
const fixtures = @import("store_fixtures.zig");
const Snapshot = fixtures.Snapshot;
const Store = fixtures.Store;
const Transaction = fixtures.Transaction;

const gpa = testing.allocator;
const io = testing.io;

/// A store with one page that says 0, on a disk whose syncs can be counted and made to fail.
const Fixture = struct {
    tmp: testing.TmpDir,
    fio: FaultIo,
    store: Store,
    id: u32,

    fn init(self: *Fixture) !void {
        comptime assert(fixtures.small.is_commit_synced);
        self.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        self.fio.init(io, .{ .write = .none, .read = .none, .after_calls = 0 });
        var options = fixtures.patient();
        options.sync_policy = .fsync;
        try self.store.open(self.over(), gpa, self.tmp.dir, fixtures.name, options);
        errdefer self.store.close(self.over());

        var tx: Transaction = undefined;
        try fixtures.begin(&self.store, self.over(), &tx);
        self.id = try fixtures.create(&tx, self.over(), 0);
        try tx.commit(self.over());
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
        assert(self.fio.plan.write == .none);
        return self.fio.io();
    }

    /// Counts the page up in `tx`, and gives the turn away.
    fn start(self: *Fixture, tx: *Transaction) !void {
        assert(!self.store.writing);
        try fixtures.begin(&self.store, self.over(), tx);
        errdefer tx.rollback(self.over());
        const value = try fixtures.get(tx, self.over(), self.id);
        try fixtures.put(tx, self.over(), self.id, value + 1);
        try tx.commit_start(self.over());
        assert(tx.state == .started);
        assert(!self.store.writing);
    }

    fn seen(self: *Fixture) !u64 {
        assert(self.id >= fixtures.page_id_first);
        assert(self.fio.plan.read == .none);
        assert(self.store.snapshots.next >= 1);
        return fixtures.last(&self.store, self.over(), self.id);
    }
};

test "group: one sync does for all who wait, and nobody sees a commit before" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const over = fixture.over();

    var first: Transaction = undefined;
    var second: Transaction = undefined;
    var third: Transaction = undefined;
    const syncs = fixture.fio.sync_calls;
    try fixture.start(&first);
    try fixture.start(&second); // Goes on from what the first has written.
    try fixture.start(&third);
    try testing.expectEqual(syncs, fixture.fio.sync_calls);
    try testing.expectEqual(0, try fixture.seen());

    try second.commit_finish(over);
    try testing.expectEqual(syncs + 1, fixture.fio.sync_calls);
    try testing.expectEqual(2, try fixture.seen()); // Not 3: whoever made that one still waits.
    try first.commit_finish(over);
    try testing.expectEqual(2, try fixture.seen());
    try third.commit_finish(over);
    try testing.expectEqual(3, try fixture.seen());
    try testing.expectEqual(syncs + 1, fixture.fio.sync_calls);
    try testing.expectEqual(2, fixture.store.versions_count(over)); // Of the page and of page 1.
}

test "group: who must not go on without the last commit waits for it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const over = fixture.over();

    var first: Transaction = undefined;
    try fixture.start(&first);
    var before = try fixture.store.begin_read(over);
    const syncs = fixture.fio.sync_calls;
    var last = try fixture.store.begin_read_last(over);
    try testing.expectEqual(syncs + 1, fixture.fio.sync_calls);
    try testing.expectEqual(1, try fixtures.see(&last, over, fixture.id));
    try testing.expectEqual(0, try fixtures.see(&before, over, fixture.id));
    try testing.expectEqual(1, try fixture.seen()); // It is durable, so everybody may see it.
    try testing.expect(last.is_newest(over));
    try testing.expect(!before.is_newest(over));
    last.end(over);
    before.end(over);
    try first.commit_finish(over);

    // One that has changed nothing has read what the last commit has.
    var second: Transaction = undefined;
    try fixture.start(&second);
    var third: Transaction = undefined;
    try fixtures.begin(&fixture.store, over, &third);
    try testing.expectEqual(2, try fixtures.get(&third, over, fixture.id));
    try testing.expectEqual(1, try fixture.seen());
    try third.commit(over);
    try testing.expectEqual(2, try fixture.seen());
    try second.commit_finish(over);
    try testing.expectEqual(syncs + 2, fixture.fio.sync_calls);

    // And so has one that tells somebody before it ends.
    var fourth: Transaction = undefined;
    try fixture.start(&fourth);
    var fifth: Transaction = undefined;
    try fixtures.begin(&fixture.store, over, &fifth);
    try fifth.await_base(over);
    try testing.expectEqual(3, try fixture.seen());
    fifth.rollback(over);
    try fourth.commit_finish(over);
    try testing.expectEqual(syncs + 3, fixture.fio.sync_calls);
}

test "group: a failed sync takes all commits that wait, and whatever builds on them" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const over = fixture.over();

    var kept: Transaction = undefined;
    try fixture.start(&kept);
    try kept.commit_finish(over);
    var transactions: [3]Transaction = undefined;
    try fixture.start(&transactions[0]);
    try fixture.start(&transactions[1]);
    try fixtures.begin(&fixture.store, over, &transactions[2]);
    try testing.expectEqual(3, try fixtures.get(&transactions[2], over, fixture.id));

    fixture.fio.plan.sync_fail_after = fixture.fio.sync_calls;
    try testing.expectError(error.InputOutput, transactions[1].commit_finish(over));
    fixture.fio.plan.sync_fail_after = null;
    try testing.expectError(error.Failed, transactions[0].commit_finish(over));
    try testing.expectError(error.Failed, fixture.store.begin_read_last(over));
    try testing.expectError(error.Failed, transactions[2].await_base(over));
    try testing.expectEqual(1, try fixture.seen());
    for (&transactions) |*tx| tx.rollback(over);

    // The next one goes on from the last commit that the disk has.
    var next: Transaction = undefined;
    try fixture.start(&next);
    try testing.expectEqual(1, try fixture.seen());
    try next.commit_finish(over);
    try testing.expectEqual(2, try fixture.seen());
}

test "group: a transaction that has read a lost commit cannot be committed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const over = fixture.over();

    var first: Transaction = undefined;
    var second: Transaction = undefined;
    var third: Transaction = undefined;
    for (0..2) |round| {
        try fixture.start(&first);
        try fixtures.begin(&fixture.store, over, &second);
        if (round == 1) try fixtures.put(&second, over, fixture.id, 100);
        fixture.fio.plan.sync_fail_after = fixture.fio.sync_calls;
        try testing.expectError(error.InputOutput, first.commit_finish(over));
        fixture.fio.plan.sync_fail_after = null;
        try testing.expectError(error.Failed, second.commit(over));
        first.rollback(over);
        second.rollback(over);
        try testing.expectEqual(round, try fixture.seen());
        try fixture.start(&third);
        try third.commit_finish(over);
    }
}

test "group: a write-back between two halves of a commit, and none that is left" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const over = fixture.over();

    var first: Transaction = undefined;
    var second: Transaction = undefined;
    try fixture.start(&first);
    try fixture.store.checkpoint(over); // Makes it durable first, so everybody may see it.
    try testing.expectEqual(1, try fixture.seen());
    try fixture.start(&second);
    try first.commit_finish(over);
    try testing.expectEqual(1, try fixture.seen());
    try second.commit_finish(over);
    try testing.expectEqual(2, try fixture.seen());
    try fixture.store.checkpoint(over);
    try testing.expectEqual(0, fixture.store.versions_count(over));
}

/// Somebody who begins to read while the disk is at work, where a commit has a sync to wait for.
const Meanwhile = struct {
    var store: ?*Store = null;
    var reader: ?Snapshot = null;

    fn sync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        const fio: *FaultIo = @ptrCast(@alignCast(userdata));
        assert(fio.plan.sync_fail_after == null);
        if (store) |from| {
            assert(reader == null);
            reader = from.begin_read(io) catch return error.InputOutput;
        }
        store = null;
        return fio.inner.vtable.fileSync(fio.inner.userdata, file);
    }
};

test "group: a write-back while somebody begins to read what was there before the log" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const over = fixture.over();
    // Opened again, it has the page in the page file, and no log until the next commit.
    fixture.store.close(over);
    var options = fixtures.patient();
    options.sync_policy = .fsync;
    try fixture.store.open(over, gpa, fixture.tmp.dir, fixtures.name, options);

    fixture.fio.vtable.fileSync = Meanwhile.sync;
    var first: Transaction = undefined;
    try fixture.start(&first);
    Meanwhile.store = &fixture.store;
    try fixture.store.checkpoint(over);
    var before = Meanwhile.reader.?;
    const seen_before = fixtures.see(&before, over, fixture.id);
    before.end(over);
    try first.commit_finish(over);
    try testing.expectEqual(0, try seen_before);
    try testing.expectEqual(1, try fixture.seen());
    try testing.expect(fixture.store.versions_count(over) > 0);

    // The process ends here, and the next one still finds the commit in the log.
    fixture.store.disk.?.close(over, gpa);
    fixture.store.deinit_memory();
    try fixture.store.open(over, gpa, fixture.tmp.dir, fixtures.name, options);
    try testing.expectEqual(1, try fixture.seen());
}

/// Somebody who commits and reads in the middle of a sync that a write-back waits for.
const Beside = struct {
    var fixture: ?*Fixture = null;
    var syncs_before: u32 = 0;
    var seen: u64 = 0;

    fn sync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        const fio: *FaultIo = @ptrCast(@alignCast(userdata));
        assert(fio.plan.sync_fail_after == null);
        if (fixture != null and syncs_before == 0) {
            const owner = fixture.?;
            fixture = null;
            run(owner) catch return error.InputOutput;
        } else syncs_before -|= 1;
        return fio.inner.vtable.fileSync(fio.inner.userdata, file);
    }

    fn run(owner: *Fixture) !void {
        assert(fixture == null);
        assert(!owner.store.moving.tryLock());
        var tx: Transaction = undefined;
        try owner.start(&tx);
        try tx.commit_finish(owner.over());
        seen = try owner.seen();
    }
};

test "group: others commit and read while a commit writes the log back" {
    const commits = 40;
    var step: u32 = 0;
    while (true) : (step += 1) {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const over = fixture.over();
        const store = &fixture.store;

        var first: Transaction = undefined;
        for (0..commits - 1) |_| { // Enough for a few segments.
            try fixture.start(&first);
            try first.commit_finish(over);
        }
        try testing.expectEqual(0, store.stats.write_backs);
        store.options.write_back_bytes = 1; // Every commit finds the log long enough.
        store.write_back_at = 1;
        try fixture.start(&first);
        fixture.fio.vtable.fileSync = Beside.sync;
        Beside.syncs_before = 1 + step; // One is for the commit itself.
        Beside.fixture = &fixture;
        try first.commit_finish(over);
        try testing.expectEqual(null, store.stats.write_back_error);
        try testing.expect(store.stats.write_backs >= 1);
        const is_last = Beside.fixture != null;
        Beside.fixture = null;
        if (is_last) break;

        try testing.expectEqual(commits + 1, Beside.seen);
        try testing.expectEqual(commits + 1, try fixture.seen());
        // The write-back was only of the first one, and the process ends.
        try testing.expect(store.versions_count(over) > 0);
        store.disk.?.close(over, gpa);
        store.deinit_memory();
        var options = fixtures.patient();
        options.sync_policy = .fsync;
        try store.open(over, gpa, fixture.tmp.dir, fixtures.name, options);
        try testing.expectEqual(commits + 1, try fixture.seen());
    }
    try testing.expect(step >= 4); // The pages, page 0, and a directory for each segment.
}

test "group: in memory a commit has two halves as well" {
    var store: Store = undefined;
    try store.open_memory(gpa, fixtures.small);
    defer store.close(io);

    var first: Transaction = undefined;
    var second: Transaction = undefined;
    try fixtures.begin(&store, io, &first);
    const id = try fixtures.create(&first, io, 1);
    try first.commit(io);
    try fixtures.begin(&store, io, &first);
    try fixtures.put(&first, io, id, 2);
    try first.commit_start(io);
    try fixtures.begin(&store, io, &second);
    try testing.expectEqual(2, try fixtures.get(&second, io, id));
    try fixtures.put(&second, io, id, 3);
    try testing.expectEqual(1, try fixtures.last(&store, io, id));
    try second.commit(io);
    try testing.expectEqual(3, try fixtures.last(&store, io, id));
    try first.commit_finish(io);
    try testing.expectEqual(3, try fixtures.last(&store, io, id));
}
