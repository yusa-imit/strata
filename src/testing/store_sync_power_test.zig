//! Random lives of a store whose commits do not wait for the disk (`Options.is_commit_synced` off,
//! ADR-0007 section 4). The note of each commit is its number, so whatever a power cut has left
//! says which commit it is. It may be any since the last `Store.sync`, but it has to be one of
//! them, with all of its pages and nothing of a later one.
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

const seeds: u32 = 60;
const images: u32 = 12;

const Stats = struct {
    commits: u64 = 0,
    write_backs: u64 = 0,
    /// Those of them that were not part of a commit.
    write_backs_called: u64 = 0,
    sync_failures: u64 = 0,
    /// Images with the last commit, with an older one, and with the one of the last sync.
    newest: u64 = 0,
    older: u64 = 0,
    oldest: u64 = 0,
};

test "store power cut: without a sync of its own a commit may go, but never a part of one" {
    var stats: Stats = .{};
    for (1..seeds + 1) |seed| {
        errdefer std.log.err("seed {d}", .{seed});
        try live(seed, &stats);
    }
    errdefer std.log.err("{any}", .{stats});
    inline for (@typeInfo(Stats).@"struct".field_names) |name| {
        try testing.expect(@field(stats, name) >= 10);
    }
}

const Life = struct {
    disk: power_cut.Disk,
    fio: fault_io.FaultIo,
    options: pages.Options,
    /// The pages of each commit, from number 0 on, the empty store.
    commits: std.ArrayList(Map),
    /// The last commit that a sync has covered.
    durable: usize,
    next_value: u64,

    fn deinit(life: *Life) void {
        assert(life.commits.items.len >= 1);
        assert(life.durable <= life.newest());
        for (life.commits.items) |*map| map.deinit(gpa);
        life.commits.deinit(gpa);
        life.disk.deinit();
    }

    fn newest(life: *const Life) usize {
        assert(life.commits.items.len >= 1);
        assert(life.next_value >= 1);
        return life.commits.items.len - 1;
    }

    /// The store as a process finds it that starts now. Commits that it does not have are gone.
    fn forget_after(life: *Life, number: usize) void {
        assert(number >= life.durable);
        assert(number <= life.newest());
        while (life.newest() > number) {
            var map = life.commits.pop().?;
            map.deinit(gpa);
        }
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
    life.options = pages.small;
    life.options.sync_policy = .fsync;
    life.options.is_commit_synced = false;
    life.options.write_back_bytes = 512 * random.intRangeAtMost(u64, 8, 200);
    life.options.transaction_pages_max = random.intRangeAtMost(u32, 1, 24);
    if (random.boolean()) life.options.write_back_by = .caller;
    life.durable = 0;
    life.next_value = 1;
    life.commits = .empty;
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
    life.disk.cut_after = random.intRangeAtMost(u32, 20, 900);
    for (0..20) |_| { // One process after the other.
        process(&life, dir, random, stats) catch |err| if (!life.disk.is_off()) return err;
        if (life.disk.is_off()) break;
    }
    life.disk.cut_after = @min(life.disk.cut_after.?, life.disk.calls);
    for (0..images) |number| {
        errdefer std.log.err("image {d}, cut at change {d}", .{ number, life.disk.calls });
        try check_image(&life, tmp.dir, random, stats);
        try tmp.dir.deleteTree(io, "image");
    }
}

/// Opens the store, and commits and syncs until the disk fails, or until it was enough.
fn process(life: *Life, dir: Io.Dir, random: std.Random, stats: *Stats) !void {
    const over = life.fio.io();
    assert(!life.disk.is_off());
    assert(life.fio.plan.sync_fail_after == null);
    var store: pages.Store = undefined;
    try store.open(over, gpa, dir, pages.name, life.options);
    var is_closed = false;
    defer if (!is_closed) { // A kill.
        const cut_after = life.disk.cut_after.?;
        life.disk.cut_after = @min(cut_after, life.disk.calls);
        store.disk.?.close(over, gpa);
        store.deinit_memory();
        if (life.disk.calls < cut_after) life.disk.cut_after = cut_after;
    };
    // The system goes on after a kill, so nothing has been lost, but after a failed sync.
    life.forget_after(try number_of(&store, over));
    try fixtures.audit(&store, over, &life.commits.items[life.newest()]);
    for (0..random.uintLessThan(usize, 100)) |_| switch (random.uintLessThan(u32, 20)) {
        0, 1 => {
            const newest = life.newest();
            const is_failing = random.uintLessThan(u32, 6) == 0;
            if (is_failing) life.fio.plan.sync_fail_after = life.fio.sync_calls;
            defer life.fio.plan.sync_fail_after = null;
            store.sync(over) catch |err| {
                if (life.disk.is_off()) return err;
                stats.sync_failures += 1;
                var tx: pages.Transaction = undefined;
                try testing.expectError(error.Failed, commit(life, &store, &tx, over, random));
                return; // There is nothing to do but to start again.
            };
            life.durable = newest;
        },
        2 => {
            const newest = life.newest();
            try store.checkpoint(over);
            life.durable = newest;
        },
        3, 4 => {
            const is_due = store.is_write_back_due();
            const write_backs = store.stats.write_backs;
            store.write_back_log(over);
            if (life.disk.is_off()) return error.InputOutput;
            try testing.expect(!store.is_write_back_due());
            if (!is_due) continue;
            try testing.expectEqual(.caller, life.options.write_back_by);
            try testing.expectEqual(write_backs + 1, store.stats.write_backs);
            life.durable = life.newest();
            stats.write_backs_called += 1;
        },
        else => {
            var tx: pages.Transaction = undefined;
            try commit(life, &store, &tx, over, random);
            stats.commits += 1;
        },
    };
    stats.write_backs += store.stats.write_backs;
    if (random.boolean()) return;
    store.close(over);
    is_closed = true;
    if (!life.disk.is_off()) life.durable = life.newest();
}

fn commit(
    life: *Life,
    store: *pages.Store,
    tx: *pages.Transaction,
    over: Io,
    random: std.Random,
) !void {
    assert(!store.options.is_commit_synced);
    assert(!store.writing);
    var after = try life.commits.items[life.newest()].clone(gpa);
    errdefer after.deinit(gpa);
    try store.begin_write(tx, over, .none);
    errdefer tx.rollback(over);
    for (0..random.intRangeAtMost(usize, 1, 12)) |_| {
        const value = life.next_value;
        life.next_value += 1;
        const known = after.count();
        if (known == 0 or random.uintLessThan(u32, 3) == 0) {
            try after.put(gpa, try pages.create(tx, over, value), value);
            continue;
        }
        var it = after.keyIterator();
        for (0..random.uintLessThan(u32, known)) |_| _ = it.next();
        const id = it.next().?.*;
        if (random.uintLessThan(u32, 4) == 0) {
            try tx.free(over, id);
            assert(after.remove(id));
        } else {
            try pages.put(tx, over, id, value);
            after.putAssumeCapacity(id, value);
        }
    }
    try life.commits.ensureUnusedCapacity(gpa, 1);
    var note: pages.Note = @splat(0);
    std.mem.writeInt(u64, note[0..8], life.newest() + 1, .little);
    tx.note_set(note);
    try tx.commit(over);
    life.commits.appendAssumeCapacity(after);
}

fn number_of(store: *pages.Store, over: Io) !usize {
    var snapshot = try store.begin_read(over);
    defer snapshot.end(over);
    const note = try snapshot.note(over);
    assert(std.mem.allEqual(u8, note[8..], 0));
    assert(!store.writing);
    return @intCast(std.mem.readInt(u64, note[0..8], .little));
}

fn check_image(life: *Life, out: Io.Dir, random: std.Random, stats: *Stats) !void {
    assert(life.disk.cut_after != null);
    assert(life.durable <= life.newest());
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

    const number = try number_of(&store, io);
    try testing.expect(number >= life.durable);
    // The commit during which the power went may be there, and nobody has the pages of it.
    if (number > life.newest()) return testing.expectEqual(life.newest() + 1, number);
    try fixtures.audit(&store, io, &life.commits.items[number]);
    if (number == life.newest()) stats.newest += 1 else stats.older += 1;
    if (number == life.durable and number < life.newest()) stats.oldest += 1;
}
