//! Random lives of a store with commits that overlap (ADR-0006 section 6): several have been
//! started and wait for the disk, in any order, while others write on top of them, others read,
//! syncs fail, the process is killed, and at the end the power goes. The note of each commit is its
//! number, so whatever is there says which commit it is. Now and then somebody begins to read while
//! a sync is at work, and stays for some time, or somebody writes while a commit writes back.
//!
//! What must hold: a reader sees all of one commit, one that a power cut would leave, and never an
//! older one than the last whose `commit_finish` has returned. A power cut leaves that one or a
//! later one, and nothing of any other. After a failed sync the store goes on from what readers
//! have seen.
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
const Map = std.AutoHashMapUnmanaged(u32, u64);

const seeds: u32 = 80;
const images: u32 = 12;
const flights_max: u32 = 5;

const Stats = struct {
    commits: u64 = 0,
    write_backs: u64 = 0,
    kills: u64 = 0,
    sync_failures: u64 = 0,
    /// Commits that such a failure has taken, and transactions that had read one of them.
    lost: u64 = 0,
    misled: u64 = 0,
    /// Readers that have begun during a sync, and those of them that saw an older commit.
    readers: u64 = 0,
    readers_behind: u64 = 0,
    /// Commits that have begun, and those of them that were through, during a write-back.
    beside: u64 = 0,
    beside_done: u64 = 0,
    /// Most commits that one sync was for.
    group_max: u64 = 0,
    /// Images with the last commit, and with an older one.
    newest: u64 = 0,
    older: u64 = 0,
};

test "store power cut: commits that overlap go in their order, and none that was acknowledged" {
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

/// A commit that waits for the disk.
const Flight = struct { tx: pages.Transaction, number: usize };

const Life = struct {
    random: std.Random,
    disk: power_cut.Disk,
    fio: fault_io.FaultIo,
    sync_inner: *const fn (?*anyopaque, Io.File) Io.File.SyncError!void,
    options: pages.Options,
    store: pages.Store,
    /// The pages of each commit, from number 0 on, the empty store.
    commits: std.ArrayList(Map),
    /// The last commit that has been acknowledged.
    acknowledged: usize,
    flights: [flights_max]Flight,
    flights_count: u32,
    /// Somebody who has begun to read in the middle of a sync, or will in the next one.
    reader: ?pages.Snapshot,
    is_reader_due: bool,
    /// Somebody will write in the middle of the next write-back that leaves room for it.
    is_writer_due: bool,
    /// What went wrong there, but for a disk that is off.
    beside_error: ?anyerror,
    next_value: u64,
    stats: *Stats,

    fn deinit(life: *Life) void {
        assert(life.flights_count == 0);
        assert(life.acknowledged <= life.newest());
        for (life.commits.items) |*map| map.deinit(gpa);
        life.commits.deinit(gpa);
        life.disk.deinit();
    }

    /// `fileSync` of `fio`: others go on while the disk is at work.
    fn sync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        const fio: *fault_io.FaultIo = @ptrCast(@alignCast(userdata));
        const life: *Life = @fieldParentPtr("fio", fio);
        assert(life.fio.vtable.fileSync == sync);
        if (life.is_reader_due) {
            assert(life.reader == null);
            life.is_reader_due = false;
            life.reader = life.store.begin_read(io) catch return error.InputOutput;
        }
        if (life.is_writer_due and !life.store.writing and life.flights_count < flights_max) {
            // A write-back without the turn, for nobody else writes the page file.
            const pages_file = life.store.disk.?.pages.file.handle;
            if (file.handle == pages_file.handle) life.write_beside();
        }
        return life.sync_inner(userdata, file);
    }

    fn write_beside(life: *Life) void {
        assert(life.is_writer_due);
        assert(life.beside_error == null);
        life.is_writer_due = false;
        const result = result: {
            life.start() catch |err| break :result err;
            life.stats.beside += 1;
            if (life.random.boolean()) break :result;
            life.finish_at(life.flights_count - 1) catch |err| break :result err;
            life.stats.beside_done += 1;
        };
        result catch |err| if (!life.disk.is_off()) {
            life.beside_error = err;
        };
    }

    /// The reader still sees all of the commit that it began at.
    fn end_reader(life: *Life) !void {
        life.is_reader_due = false;
        assert(life.acknowledged <= life.newest());
        var snapshot = life.reader orelse return;
        life.reader = null;
        const over = life.fio.io();
        defer snapshot.end(over);

        const note = try snapshot.note(over);
        assert(std.mem.allEqual(u8, note[8..], 0));
        const number: usize = @intCast(std.mem.readInt(u64, note[0..8], .little));
        try testing.expect(number <= life.newest());
        var it = life.commits.items[number].iterator();
        while (it.next()) |entry| {
            const value = try pages.see(&snapshot, over, entry.key_ptr.*);
            try testing.expectEqual(entry.value_ptr.*, value);
        }
        life.stats.readers += 1;
        if (number < life.newest()) life.stats.readers_behind += 1;
    }

    fn newest(life: *const Life) usize {
        assert(life.commits.items.len >= 1);
        assert(life.next_value >= 1);
        return life.commits.items.len - 1;
    }

    /// Commits after `number` have not happened.
    fn forget_after(life: *Life, number: usize) void {
        assert(number >= life.acknowledged);
        assert(number <= life.newest());
        while (life.newest() > number) {
            var map = life.commits.pop().?;
            map.deinit(gpa);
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

    /// Writes on top of the last commit, whether that is on the disk or not, and starts to commit.
    fn start(life: *Life) !void {
        const over = life.fio.io();
        assert(life.flights_count < flights_max);
        const flight = &life.flights[life.flights_count];
        var after = try life.commits.items[life.newest()].clone(gpa);
        errdefer after.deinit(gpa);
        try life.store.begin_write(&flight.tx, over, .none);
        errdefer flight.tx.rollback(over);
        for (0..life.random.intRangeAtMost(usize, 1, 8)) |_| try life.change(&flight.tx, &after);
        try life.commits.ensureUnusedCapacity(gpa, 1);
        flight.number = life.newest() + 1;
        var note: pages.Note = @splat(0);
        std.mem.writeInt(u64, note[0..8], flight.number, .little);
        flight.tx.note_set(note);
        try flight.tx.commit_start(over);
        life.commits.appendAssumeCapacity(after);
        life.flights_count += 1;
        life.stats.commits += 1;
    }

    /// Waits for one of the commits, not the oldest first.
    fn finish(life: *Life) !void {
        assert(life.flights_count >= 1);
        assert(life.flights_count <= flights_max);
        const result = life.finish_at(life.random.uintLessThan(u32, life.flights_count));
        if (life.beside_error) |err| return err;
        return result;
    }

    fn finish_at(life: *Life, index: u32) !void {
        assert(index < life.flights_count);
        assert(life.flights_count <= flights_max);
        const flight = &life.flights[index];
        const syncs = life.fio.sync_calls;
        const result = flight.tx.commit_finish(life.fio.io());
        if (result) |_| {
            life.acknowledged = @max(life.acknowledged, flight.number);
            if (life.fio.sync_calls > syncs) {
                life.stats.group_max = @max(life.stats.group_max, life.flights_count);
            }
        } else |_| flight.tx.rollback(life.fio.io());
        life.flights_count -= 1;
        // No gap: a transaction that has been started may be moved.
        if (index < life.flights_count) flight.* = life.flights[life.flights_count];
        return result;
    }

    /// A sync fails while all of them wait, and perhaps somebody writes.
    fn fail(life: *Life) !void {
        const over = life.fio.io();
        assert(life.fio.plan.sync_fail_after == null);
        assert(!life.store.writing);
        life.is_writer_due = false;
        try life.end_reader(); // Nobody can write again before it has gone.
        var late: pages.Transaction = undefined;
        const is_misled = life.flights_count > 0 and life.random.boolean();
        if (is_misled) try life.store.begin_write(&late, over, .none);
        const before = life.flights_count;
        life.fio.plan.sync_fail_after = life.fio.sync_calls;
        const seen = try life.number_seen();
        for (life.flights[0..before]) |*flight| {
            if (flight.tx.commit_finish(over)) |_| { // Another sync was for this one too.
                try testing.expect(flight.number <= life.newest());
                life.acknowledged = @max(life.acknowledged, flight.number);
            } else |_| {
                try testing.expect(flight.number > seen);
                flight.tx.rollback(over);
                life.stats.lost += 1;
            }
        }
        life.flights_count = 0;
        life.fio.plan.sync_fail_after = null;
        if (is_misled) {
            const lost = life.newest() > try life.number_seen();
            const result = late.commit(over);
            if (lost) try testing.expectError(error.Failed, result) else try result;
            if (lost) late.rollback(over);
            if (lost) life.stats.misled += 1;
        }
        if (life.disk.is_off()) return error.InputOutput;
        life.stats.sync_failures += 1;
        // The next one that writes makes up for it, and then the lost ones can never be back.
        var tx: pages.Transaction = undefined;
        try life.store.begin_write(&tx, over, .none);
        tx.rollback(over);
        life.forget_after(try life.number_seen());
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

    fn look(life: *Life) !void {
        const number = try life.number_seen();
        assert(life.newest() >= life.acknowledged);
        assert(!life.store.writing);
        try testing.expect(number >= life.acknowledged);
        try testing.expect(number <= life.newest());
        try fixtures.audit(&life.store, life.fio.io(), &life.commits.items[number]);
    }

    fn op(life: *Life) !void {
        const over = life.fio.io();
        assert(life.flights_count <= flights_max);
        assert(!life.store.writing);
        if (life.random.uintLessThan(u32, 8) == 0) {
            if (life.reader == null) life.is_reader_due = true else try life.end_reader();
        }
        if (life.random.uintLessThan(u32, 4) == 0) life.is_writer_due = true;
        switch (life.random.uintLessThan(u32, 100)) {
            0...44 => if (life.flights_count < flights_max) try life.start(),
            45...79 => if (life.flights_count > 0) try life.finish(),
            80...89 => try life.look(),
            90...92 => {
                var snapshot = try life.store.begin_read_last(over);
                snapshot.end(over);
                try testing.expectEqual(life.newest(), try life.number_seen());
            },
            93...95 => {
                const is_alone = life.reader == null;
                try life.store.checkpoint(over);
                if (is_alone) try testing.expectEqual(life.newest(), try life.number_seen());
            },
            else => try life.fail(),
        }
    }

    /// Opens the store, and works until the disk fails, or until it was enough.
    fn process(life: *Life, dir: Io.Dir) !void {
        const over = life.fio.io();
        assert(life.flights_count == 0);
        assert(!life.disk.is_off());
        assert(life.fio.plan.sync_fail_after == null);
        try life.store.open(over, gpa, dir, pages.name, life.options);
        // The system goes on after a kill, so it has all that was written.
        const number = life.number_seen() catch |err| return life.kill(err);
        if (number > life.newest()) return life.kill(error.UnknownCommit);
        life.forget_after(number);
        for (0..life.random.uintLessThan(usize, 120)) |_| {
            if (life.disk.is_off()) return life.kill(error.InputOutput); // In a write-back.
            life.op() catch |err| return life.kill(err);
        }
        life.stats.write_backs += life.store.stats.write_backs;
        if (life.random.boolean()) return life.kill({});
        life.is_writer_due = false;
        while (life.flights_count > 0) life.finish() catch |err| return life.kill(err);
        life.end_reader() catch |err| return life.kill(err);
        life.store.close(over);
    }

    /// The process ends, and writes nothing any more.
    fn kill(life: *Life, reason: anyerror!void) !void {
        const over = life.fio.io();
        const cut_after = life.disk.cut_after.?;
        const calls = life.disk.calls;
        assert(life.flights_count <= flights_max);
        life.disk.cut_after = @min(cut_after, calls);
        life.is_writer_due = false;
        for (life.flights[0..life.flights_count]) |*flight| {
            if (flight.tx.commit_finish(over)) |_| {} else |_| flight.tx.rollback(over);
        }
        life.flights_count = 0;
        life.is_reader_due = false;
        if (life.reader) |*snapshot| snapshot.end(over);
        life.reader = null;
        life.store.disk.?.close(over, gpa);
        life.store.deinit_memory();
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
    life.options.write_back_bytes = 512 * random.intRangeAtMost(u64, 8, 200);
    life.options.transaction_pages_max = random.intRangeAtMost(u32, 1, 24);
    life.acknowledged = 0;
    life.flights_count = 0;
    life.reader = null;
    life.is_reader_due = false;
    life.is_writer_due = false;
    life.beside_error = null;
    life.next_value = 1;
    life.commits = .empty;
    life.stats = stats;
    life.disk.init(gpa);
    defer life.deinit();
    try life.commits.append(gpa, .empty);
    {
        var store: pages.Store = undefined;
        try store.open(io, gpa, dir, pages.name, life.options);
        store.close(io);
    }
    try life.disk.adopt(io, dir, "image");
    life.fio.init(io, .{ .write = .none, .read = .none, .after_calls = 0, .disk = &life.disk });
    life.sync_inner = life.fio.vtable.fileSync;
    life.fio.vtable.fileSync = Life.sync;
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
    assert(life.acknowledged <= life.newest());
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
    try testing.expect(number >= life.acknowledged);
    // The commit during which the power went may be there, and nobody has the pages of it.
    if (number > life.newest()) return testing.expectEqual(life.newest() + 1, number);
    try fixtures.audit(&store, io, &life.commits.items[number]);
    if (number == life.newest()) life.stats.newest += 1 else life.stats.older += 1;
}
