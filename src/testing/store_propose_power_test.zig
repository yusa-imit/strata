//! Random lives of a store with commits that others have to agree to (ADR-0007 section 5). Up to
//! some of them are proposed and wait, in one line, while the next transactions build on them,
//! others read, the process is killed, and at the end the power goes. Now and then a word comes
//! that the first ones count, or that none of them does. There is one thread: whoever would have to
//! wait lets the others do something instead (`Life.wait`). The note of each commit is its number,
//! so whatever is there says which commit it is.
//!
//! What must hold: a transaction sees what it builds on, and a reader the last commit that counts,
//! each with all of its pages. One that does not count is never seen by anybody afterwards, neither
//! after a kill nor after a power cut, which leaves some commit since the last sync.
//!
//! Allocation: `std.testing.allocator`. Everything is reproducible from the seed.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("fault_io.zig");
const fixtures = @import("store_power_fixtures.zig");
const pages = @import("../store/store_fixtures.zig");
const power_cut = @import("power_cut.zig");

const io = testing.io;
const gpa = testing.allocator;
const Lsn = pages.Lsn;
const Map = std.AutoHashMapUnmanaged(u32, u64);

const seeds: u32 = 80;
const images: u32 = 12;
const flights_max: u32 = 6;

/// A commit, and all pages with it.
const Commit = struct { lsn: Lsn, pages: Map };

const Stats = struct {
    commits: u64 = 0,
    /// Commits that counted, and that did not.
    settled: u64 = 0,
    lost: u64 = 0,
    /// Most commits that one word was for.
    settled_max: u64 = 0,
    /// Transactions that found out before their end that they have read what does not count.
    misled: u64 = 0,
    /// Times that somebody would have had to wait.
    waits: u64 = 0,
    write_backs: u64 = 0,
    kills: u64 = 0,
    readers: u64 = 0,
    /// Images with the last commit that counts, and with an older one.
    newest: u64 = 0,
    older: u64 = 0,
};

test "store power cut: commits count in their order, and nothing is left of those that do not" {
    var stats: Stats = .{};
    for (1..seeds + 1) |seed| {
        errdefer std.log.err("seed {d}", .{seed});
        try live(seed, &stats);
    }
    errdefer std.log.err("{any}", .{stats});
    inline for (@typeInfo(Stats).@"struct".field_names) |name| {
        try testing.expect(@field(stats, name) >= 4);
    }
}

/// A commit that waits for the word on it.
const Flight = struct { tx: pages.Transaction, number: usize };

const Life = struct {
    random: std.Random,
    disk: power_cut.Disk,
    fio: fault_io.FaultIo,
    options: pages.Options,
    store: pages.Store,
    /// From number 0 on, the empty store.
    commits: std.ArrayList(Commit),
    /// The last commit that counts, and the last one that may, if the power went meanwhile.
    settled: usize,
    settling: usize,
    /// The last commit that a sync has covered.
    durable: usize,
    flights: [flights_max]Flight,
    flights_count: u32,
    reader: ?struct { snapshot: pages.Snapshot, number: usize },
    /// What went wrong while somebody would have waited.
    wait_error: ?anyerror,
    next_value: u64,
    stats: *Stats,

    fn deinit(life: *Life) void {
        assert(life.flights_count == 0);
        assert(life.durable <= life.settled);
        for (life.commits.items) |*commit| commit.pages.deinit(gpa);
        life.commits.deinit(gpa);
        life.disk.deinit();
    }

    fn newest(life: *const Life) usize {
        assert(life.commits.items.len >= 1);
        assert(life.next_value >= 1);
        return life.commits.items.len - 1;
    }

    /// Commits after `number` have not happened.
    fn forget_after(life: *Life, number: usize) void {
        assert(number >= life.settled);
        assert(number <= life.newest());
        while (life.newest() > number) {
            var commit = life.commits.pop().?;
            commit.pages.deinit(gpa);
        }
    }

    /// `futexWaitUncancelable` of `fio`: somebody waits for a word, or for those who had to hear
    /// one. The store's mutex is free.
    fn wait(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
        const fio: *fault_io.FaultIo = @ptrCast(@alignCast(userdata));
        const life: *Life = @fieldParentPtr("fio", fio);
        assert(ptr.* == expected);
        life.stats.waits += 1;
        const result = if (life.store.proposals == .open) life.judge() else life.hear();
        result catch |err| {
            if (life.wait_error == null) life.wait_error = err;
            // Nobody else is there to end it.
            life.store.take_back(fio.io());
        };
    }

    /// The word on some of the commits, or on all that are left.
    fn judge(life: *Life) !void {
        const over = life.fio.io();
        assert(life.store.proposals == .open);
        assert(life.newest() > life.settled);
        if (life.random.uintLessThan(u32, 6) == 0) {
            life.store.take_back(over);
            return life.forget_after(life.settled);
        }
        const number = life.random.intRangeAtMost(usize, life.settled + 1, life.newest());
        life.settling = number;
        try life.store.settle(over, life.commits.items[number].lsn);
        life.stats.settled += number - life.settled;
        life.stats.settled_max = @max(life.stats.settled_max, number - life.settled);
        life.settled = number;
    }

    /// Somebody hears what has become of a commit.
    fn hear(life: *Life) !void {
        assert(life.flights_count >= 1);
        assert(life.store.proposals != .open);
        try life.finish(life.random.uintLessThan(u32, life.flights_count));
    }

    /// Waits for the word on the commit of a flight, if need be.
    fn finish(life: *Life, index: u32) !void {
        const over = life.fio.io();
        assert(index < life.flights_count);
        var flight = life.flights[index];
        life.flights_count -= 1;
        life.flights[index] = life.flights[life.flights_count];
        if (flight.tx.commit_finish(over)) |_| {
            try testing.expect(flight.number <= life.settled);
        } else |err| {
            flight.tx.rollback(over);
            if (err != error.Failed) return err; // The disk.
            try testing.expect(flight.number > life.settled);
            life.stats.lost += 1;
        }
    }

    /// Changes something in `tx`, and in `after` what the transaction should see.
    fn change(life: *Life, tx: *pages.Transaction, after: *Map) !void {
        const over = life.fio.io();
        assert(tx.state == .open);
        const value = life.next_value;
        life.next_value += 1;
        const known = after.count();
        if (known == 0 or life.random.uintLessThan(u32, 3) == 0) {
            return after.put(gpa, try pages.create(tx, over, value), value);
        }
        var it = after.keyIterator();
        for (0..life.random.uintLessThan(u32, known)) |_| _ = it.next();
        const id = it.next().?.*;
        if (life.random.uintLessThan(u32, 4) == 0) {
            try tx.free(over, id);
            assert(after.remove(id));
            return;
        }
        try testing.expectEqual(after.get(id).?, try pages.get(tx, over, id));
        try pages.put(tx, over, id, value);
        after.putAssumeCapacity(id, value);
    }

    const How = enum { propose, commit };

    /// Writes on top of the last commit, whether that counts already or not.
    fn write(life: *Life, how: How) !void {
        const over = life.fio.io();
        assert(!life.store.writing);
        var tx: pages.Transaction = undefined;
        try life.store.begin_write(&tx, over, .none);
        // The word may come while this one is at work.
        const base = tx.base;
        var after = life.commits.items[life.newest()].pages.clone(gpa) catch |err| {
            tx.rollback(over);
            return err;
        };
        const number = life.newest() + 1;
        life.fill(&tx, &after, number, how) catch |err| {
            after.deinit(gpa);
            tx.rollback(over);
            if (err != error.Failed or life.disk.is_off()) return err;
            try testing.expectEqual(.lost, life.store.proposals);
            assert(life.store.snapshots.next < base);
            life.stats.misled += 1;
            return;
        };
        life.stats.commits += 1;
        // Of those that `take_back` was for, this one is the last, and it goes with them.
        if (life.newest() + 1 < number) {
            after.deinit(gpa);
            assert(life.store.proposals == .lost);
        } else try life.commits.append(gpa, .{ .lsn = tx.lsn, .pages = after });
        if (how == .commit) {
            life.settled = life.newest();
            assert(life.settled == number);
            return;
        }
        life.flights[life.flights_count] = .{ .tx = tx, .number = number };
        life.flights_count += 1;
    }

    fn fill(life: *Life, tx: *pages.Transaction, after: *Map, number: usize, how: How) !void {
        const over = life.fio.io();
        assert(tx.state == .open);
        for (0..life.random.intRangeAtMost(usize, 1, 8)) |_| try life.change(tx, after);
        if (life.store.proposals == .open and life.random.uintLessThan(u32, 8) == 0) {
            life.store.take_back(over);
            life.forget_after(life.settled);
        }
        var note: pages.Note = @splat(0);
        std.mem.writeInt(u64, note[0..8], number, .little);
        tx.note_set(note);
        assert(number > life.settled);
        switch (how) {
            .propose => {
                if (life.random.uintLessThan(u32, 4) == 0) {
                    try tx.log_ahead(over, life.random.intRangeAtMost(u32, 1, 8));
                }
                try tx.propose(over);
            },
            .commit => {
                try tx.await_base(over);
                life.settling = number;
                try tx.commit(over);
            },
        }
    }

    fn number_seen(life: *Life) !usize {
        const over = life.fio.io();
        var snapshot = try life.store.begin_read(over);
        defer snapshot.end(over);

        const note = try snapshot.note(over);
        assert(std.mem.allEqual(u8, note[8..], 0));
        assert(snapshot.lsn >= 1);
        return @intCast(std.mem.readInt(u64, note[0..8], .little));
    }

    /// Everybody sees the last commit that counts.
    fn look(life: *Life) !void {
        assert(life.newest() >= life.settled);
        assert(!life.store.writing);
        try testing.expectEqual(life.settled, try life.number_seen());
        try fixtures.audit(&life.store, life.fio.io(), &life.commits.items[life.settled].pages);
    }

    /// Somebody begins to read, or ends and has still seen one commit.
    fn read(life: *Life) !void {
        const over = life.fio.io();
        assert(life.settled <= life.newest());
        if (life.reader) |*reader| {
            defer life.reader = null;
            defer reader.snapshot.end(over);
            assert(reader.number <= life.settled);
            var it = life.commits.items[reader.number].pages.iterator();
            while (it.next()) |entry| {
                const value = try pages.see(&reader.snapshot, over, entry.key_ptr.*);
                try testing.expectEqual(entry.value_ptr.*, value);
            }
            life.stats.readers += 1;
            return;
        }
        const snapshot = try life.store.begin_read(over);
        life.reader = .{ .snapshot = snapshot, .number = life.settled };
    }

    fn op(life: *Life) !void {
        const over = life.fio.io();
        assert(life.flights_count <= flights_max);
        assert(!life.store.writing);
        switch (life.random.uintLessThan(u32, 100)) {
            0...44 => if (life.flights_count < flights_max) try life.write(.propose),
            45...47 => try life.write(.commit),
            48...59 => if (life.store.proposals == .open) try life.judge(),
            60...74 => if (life.flights_count > 0) {
                try life.finish(life.random.uintLessThan(u32, life.flights_count));
            },
            75...84 => try life.look(),
            85...89 => try life.read(),
            90...92 => {
                const before = life.settled;
                try life.store.sync(over);
                life.durable = @max(life.durable, before);
            },
            93, 94 => {
                const newest_before = life.newest();
                if (life.store.begin_read_last(over)) |snapshot| {
                    var last = snapshot;
                    last.end(over);
                    try testing.expectEqual(newest_before, life.settled);
                } else |err| if (err != error.Failed) return err;
            },
            95, 96 => {
                try life.store.checkpoint(over);
                try testing.expectEqual(life.newest(), life.settled);
                if (life.reader == null) life.durable = life.settled;
            },
            else => life.store.write_back_log(over),
        }
        if (life.wait_error) |err| return err;
    }

    /// Opens the store, and works until the disk fails, or until it was enough.
    fn process(life: *Life, dir: Io.Dir) !void {
        const over = life.fio.io();
        assert(life.flights_count == 0);
        assert(!life.disk.is_off());
        try life.store.open(over, gpa, dir, pages.name, life.options);
        // The system goes on after a kill, so it has all that was written, and no more.
        life.look() catch |err| return life.kill(err);
        for (0..life.random.uintLessThan(usize, 160)) |_| {
            if (life.disk.is_off()) return life.kill(error.InputOutput); // In a write-back.
            life.op() catch |err| return life.kill(err);
        }
        life.stats.write_backs += life.store.stats.write_backs;
        if (life.random.boolean()) return life.kill({});
        while (life.flights_count > 0) life.finish(0) catch |err| return life.kill(err);
        if (life.wait_error) |err| return life.kill(err);
        if (life.reader != null) life.read() catch |err| return life.kill(err);
        life.store.close(over);
    }

    /// The process ends, and writes nothing any more.
    fn kill(life: *Life, reason: anyerror!void) !void {
        const over = life.fio.io();
        const cut_after = life.disk.cut_after.?;
        const calls = life.disk.calls;
        assert(life.flights_count <= flights_max);
        life.disk.cut_after = @min(cut_after, calls);
        life.store.take_back(over);
        for (life.flights[0..life.flights_count]) |*flight| {
            if (flight.tx.commit_finish(over)) |_| {} else |_| flight.tx.rollback(over);
        }
        life.flights_count = 0;
        life.forget_after(life.settled);
        if (life.reader) |*reader| reader.snapshot.end(over);
        life.reader = null;
        life.store.disk.?.close(over, gpa);
        life.store.deinit_memory();
        life.wait_error = null;
        life.stats.kills += 1;
        if (calls < cut_after) life.disk.cut_after = cut_after;
        assert(life.disk.cut_after != null);
        return reason;
    }
};

fn live(seed: u64, stats: *Stats) !void {
    assert(seed >= 1);
    assert(seed <= seeds);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = try tmp.dir.createDirPathOpen(io, "db", .{ .open_options = .{ .iterate = true } });
    defer dir.close(io);
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();

    var life: Life = undefined;
    life.random = random;
    life.options = pages.small;
    life.options.sync_policy = .fsync;
    life.options.is_commit_synced = false;
    life.options.write_back_bytes = 512 * random.intRangeAtMost(u64, 8, 200);
    life.options.transaction_pages_max = random.intRangeAtMost(u32, 2, 24);
    if (random.boolean()) life.options.write_back_by = .caller;
    life.settled = 0;
    life.settling = 0;
    life.durable = 0;
    life.flights_count = 0;
    life.reader = null;
    life.wait_error = null;
    life.next_value = 1;
    life.commits = .empty;
    life.stats = stats;
    life.disk.init(gpa);
    defer life.deinit();
    {
        var store: pages.Store = undefined;
        try store.open(io, gpa, dir, pages.name, life.options);
        defer store.close(io);
        try life.commits.append(gpa, .{ .lsn = store.committed, .pages = .empty });
    }
    try life.disk.adopt(io, dir, "image");
    life.fio.init(io, .{ .write = .none, .read = .none, .after_calls = 0, .disk = &life.disk });
    life.fio.vtable.futexWaitUncancelable = Life.wait;
    life.disk.cut_after = random.intRangeAtMost(u32, 20, 900);
    for (0..20) |_| { // One process after the other.
        life.process(dir) catch |err| if (!life.disk.is_off()) return err;
        if (life.disk.is_off()) break;
    }
    life.disk.cut_after = @min(life.disk.cut_after.?, life.disk.calls);
    for (0..images) |number| {
        errdefer std.log.err("image {d}, cut at change {d}", .{ number, life.disk.calls });
        try check_image(&life, tmp.dir);
        try tmp.dir.deleteTree(io, "image");
    }
}

fn check_image(life: *Life, out: Io.Dir) !void {
    const random = life.random;
    assert(life.disk.cut_after != null);
    assert(life.durable <= life.settled);
    try life.disk.survive(io, out, switch (random.uintLessThan(u32, 6)) {
        0 => .everything,
        1 => .nothing,
        else => .{ .random = .{ .source = random, .stale = random.boolean(), .only = null } },
    });
    var image = try out.openDir(io, "image", .{ .iterate = true });
    defer image.close(io);
    var store: pages.Store = undefined;
    try store.open(io, gpa, image, pages.name, life.options);
    defer store.close(io);

    var snapshot = try store.begin_read(io);
    defer snapshot.end(io);
    const number: usize = @intCast(std.mem.readInt(u64, (try snapshot.note(io))[0..8], .little));
    try testing.expect(number >= life.durable);
    // The word came for the commits up to `settling`, and the power went before it was heard.
    try testing.expect(number <= @max(life.settled, life.settling));
    if (number > life.settled) return;
    try fixtures.audit(&store, io, &life.commits.items[number].pages);
    if (number == life.settled) life.stats.newest += 1 else life.stats.older += 1;
}
