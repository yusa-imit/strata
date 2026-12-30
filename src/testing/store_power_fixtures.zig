//! The random life of a `store.Store` beside a model of what it must hold, for
//! `store_power_test.zig`. The model of a commit is a map from page ids to the number each page was
//! filled with.
//!
//! A `Run` does whatever comes up, in transactions with savepoints and beside readers of older
//! commits, while syncs fail, the disk is full, the process is killed and started again, and at the
//! end the power goes. Then every disk that the power cut may have left (`power_cut.zig`) must open
//! and hold the last commit that was acknowledged, or the one whose `commit` came back with an
//! error that leaves it open, and nothing else. Everything is reproducible from the seed.
//!
//! Allocation: `std.testing.allocator`. I/O goes through `std.testing.io`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("fault_io.zig");
const power_cut = @import("power_cut.zig");
const freelist = @import("../page/freelist.zig");
const header = @import("../page/header.zig");
const meta_page = @import("../store/meta.zig");
const fixtures = @import("../store/store_fixtures.zig");
const store_mod = @import("../store/store.zig");
const Transaction = @import("../store/transaction.zig").Transaction;

const Disk = power_cut.Disk;
const Store = store_mod.Store;
const Map = std.AutoHashMapUnmanaged(u32, u64);

const io = testing.io;
const gpa = testing.allocator;

pub const rounds: u32 = 6;
const kills_max: u32 = 2;
const readers_max: u32 = 3;
const savepoints_max: u32 = 3;
pub const images_per_round: u32 = 16;
/// The directory of the store in the model of the disk.
const store_path = "db";

pub const Stats = struct {
    commits: u64 = 0,
    rollbacks: u64 = 0,
    spilled: u64 = 0,
    write_backs: u64 = 0,
    kills: u64 = 0,
    /// Commits that came back with an error that left them open.
    uncertain: u64 = 0,
    /// Of those, the ones an image had all the same.
    came_true: u64 = 0,
    sync_failures: u64 = 0,
    disk_full: u64 = 0,
    /// Failures that `begin_write` made up for.
    repairs: u64 = 0,
    images: u64 = 0,
    /// Images with a log, and those whose directory of it did not survive.
    images_with_log: u64 = 0,

    pub fn add(self: *Stats, other: Stats) void {
        assert(other.came_true <= other.images);
        inline for (@typeInfo(Stats).@"struct".field_names) |name| {
            @field(self, name) += @field(other, name);
        }
        assert(self.came_true <= self.images);
    }
};

const Reader = struct { snapshot: store_mod.Snapshot, pages: Map };

/// A transaction and what it should see. `points[n]` is what savepoint `n + 1` goes back to.
const Writing = struct { tx: Transaction, pages: Map, points: [savepoints_max]Map, count: u32 };

/// Initialised in place: the fault wrapper points at the disk model.
pub const Run = struct {
    tmp: testing.TmpDir,
    prng: std.Random.DefaultPrng,
    disk: Disk,
    fio: fault_io.FaultIo,
    options: store_mod.Options,
    store: Store,
    /// What the last commit has.
    pages: Map,
    /// What a commit has that may or may not have happened.
    open_end: ?Map,
    readers: [readers_max]Reader,
    readers_count: u32,
    writing: ?*Writing,
    next_value: u64,
    /// Number of the directory that holds the store the round starts from.
    base: u32,
    ops: u32,
    /// The process ends after this op.
    is_over: bool,
    stats: Stats,

    pub fn init(run: *Run, seed: u64) !void {
        assert(seed != 0);
        run.* = .{
            .tmp = testing.tmpDir(.{ .iterate = true }),
            .prng = .init(seed),
            .disk = undefined,
            .fio = undefined,
            .options = undefined,
            .store = undefined,
            .pages = .empty,
            .open_end = null,
            .readers = undefined,
            .readers_count = 0,
            .writing = null,
            .next_value = 1,
            .base = 0,
            .ops = 0,
            .is_over = false,
            .stats = .{},
        };
        errdefer run.tmp.cleanup();
        const page_sizes = [_]u32{ 512, 1024, 4096 };
        run.options.page_size = page_sizes[run.prng.random().uintLessThan(usize, 3)];
        run.choose_options();
        var dir = try run.store_dir("base0");
        defer dir.close(io);

        try run.store.open(io, gpa, dir, fixtures.name, run.options);
        run.store.close(io);
        assert(run.pages.count() == 0);
    }

    pub fn deinit(run: *Run) void {
        assert(run.writing == null);
        assert(run.readers_count == 0);
        run.pages.deinit(gpa);
        if (run.open_end) |*pages| pages.deinit(gpa);
        run.tmp.cleanup();
        run.* = undefined;
    }

    /// Other sizes for every life; the page size stays that of the file.
    fn choose_options(run: *Run) void {
        const random = run.prng.random();
        const page_size = run.options.page_size;
        assert(header.page_size_valid(page_size));
        assert(page_size <= 4096); // The model of the disk is in memory.
        run.options = .{
            .page_size = page_size,
            .page_count_max = random.intRangeAtMost(u32, 40, 400),
            .cache_pages_max = random.intRangeAtMost(u32, 1, 24),
            .transaction_pages_max = random.intRangeAtMost(u32, 1, 24),
            .sync_policy = .fsync,
            .write_back_bytes = @as(u64, page_size) * random.intRangeAtMost(u32, 4, 80),
            .log_segment_bytes_max = @as(u64, page_size) * random.intRangeAtMost(u32, 4, 40),
            .log_start_lsn = 1 + random.uintLessThan(u64, 1 << 40),
        };
        run.options.check();
    }

    fn store_dir(run: *Run, name: []const u8) !Io.Dir {
        assert(name.len >= 1);
        assert(name.len <= 16);
        var path_buf: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/" ++ store_path, .{name});
        const iterate: Io.Dir.OpenOptions = .{ .iterate = true };
        return run.tmp.dir.createDirPathOpen(io, path, .{ .open_options = iterate });
    }

    fn base_name(run: *const Run, buffer: *[16]u8) []const u8 {
        comptime assert(rounds < 1000); // So the name fits.
        assert(run.base <= rounds);
        const name = std.fmt.bufPrint(buffer, "base{d}", .{run.base}) catch unreachable; // proof: ^
        assert(name.len >= 5);
        return name;
    }

    /// One round, from the disk the last one left: lives and kills, a cut, then the images.
    pub fn round(run: *Run) !void {
        const random = run.prng.random();
        assert(run.base < rounds);
        assert(run.open_end == null);
        var name_buf: [16]u8 = undefined;
        var dir = try run.store_dir(run.base_name(&name_buf));
        defer dir.close(io);

        Disk.init(&run.disk, gpa);
        defer run.disk.deinit();

        try run.disk.adopt_tree(io, dir, store_path);
        const plan: fault_io.Plan = .{
            .write = .none,
            .read = .none,
            .after_calls = 0,
            .disk = &run.disk,
        };
        fault_io.FaultIo.init(&run.fio, io, plan);
        const kills = random.uintAtMost(u32, kills_max);
        for (0..kills + 1) |_| { // The last stop is the cut; before it, the disk stays on.
            const span: u32 = if (random.boolean()) 30 else 1200;
            run.disk.cut_after = run.disk.calls + random.uintLessThan(u32, span);
            try run.live(dir);
        }
        run.stats.kills += kills;
        for (0..images_per_round) |_| {
            const seed = random.int(u64);
            errdefer std.log.err("cut at change {d}, image {x}", .{ run.disk.calls, seed });
            _ = try run.check_image("image", seed);
            try run.tmp.dir.deleteTree(io, "image");
        }
        run.base += 1;
        const is_open_end = try run.check_image(run.base_name(&name_buf), random.int(u64));
        if (is_open_end) std.mem.swap(Map, &run.pages, &run.open_end.?);
        run.settle_open_end();
        assert(run.readers_count == 0);
    }

    fn settle_open_end(run: *Run) void {
        if (run.open_end) |*pages| {
            assert(run.stats.uncertain >= 1);
            pages.deinit(gpa);
        }
        run.open_end = null;
        assert(run.open_end == null);
    }

    /// One life of the process, until the disk fails or it has done enough.
    fn live(run: *Run, dir: Io.Dir) !void {
        const over = run.fio.io();
        assert(!run.disk.is_off());
        assert(run.writing == null);
        run.is_over = false;
        run.choose_options();
        run.store.open(over, gpa, dir, fixtures.name, run.options) catch |err| {
            return run.excuse(err);
        };
        // A kill loses nothing, but it settles what was open.
        if (run.open_end != null and !try holds(&run.store, &run.pages)) {
            std.mem.swap(Map, &run.pages, &run.open_end.?);
        }
        run.settle_open_end();
        try audit(&run.store, over, &run.pages);
        for (0..200) |_| {
            run.ops += 1;
            run.op(over) catch |err| {
                try run.excuse(err);
                break;
            };
            if (run.is_over) break;
        }
        const stats = run.store.stats;
        run.stats.spilled += stats.pages_spilled;
        run.stats.write_backs += stats.write_backs;
        run.stop(over);
    }

    /// The process ends, by a kill or for want of a disk: nothing is written any more.
    fn stop(run: *Run, over: Io) void {
        run.disk.cut_after = @min(run.disk.cut_after.?, run.disk.calls);
        if (run.writing != null) run.end_writing(over);
        run.end_readers(over);
        run.store.disk.?.close(over, gpa);
        run.store.deinit_memory();
        assert(run.writing == null);
        assert(run.readers_count == 0);
    }

    /// An error is no failure of the test if the power is off.
    fn excuse(run: *const Run, err: anyerror) !void {
        assert(run.disk.cut_after != null);
        assert(err != error.OutOfMemory);
        if (!run.disk.is_off()) return err;
    }

    /// Something, now and then with a failing sync or a full disk for as long as it takes.
    fn op(run: *Run, over: Io) !void {
        const random = run.prng.random();
        assert(run.fio.plan.write == .none);
        assert(run.fio.plan.sync_fail_after == null);
        const fault = random.uintLessThan(u32, 60);
        if (fault == 0) {
            run.fio.plan.sync_fail_after = run.fio.sync_calls + random.uintLessThan(u32, 3);
        } else if (fault == 1) {
            run.fio.plan.after_calls = run.fio.write_calls + random.uintLessThan(u32, 6);
            run.fio.plan.write = .zero;
        }
        const syncs = run.fio.sync_calls;
        const result = if (run.writing != null) run.op_write(over) else run.op_idle(over);
        const failed = if (run.fio.plan.sync_fail_after) |after|
            run.fio.sync_calls > @max(after, syncs)
        else
            run.fio.plan.write == .zero and run.fio.write_calls > run.fio.plan.after_calls;
        run.fio.plan.sync_fail_after = null;
        run.fio.plan.write = .none;
        if (failed and fault == 0) run.stats.sync_failures += 1;
        if (failed and fault == 1) run.stats.disk_full += 1;
        result catch |err| {
            if (run.disk.is_off()) return err;
            if (!failed and err != error.Failed) return err;
            if (run.writing != null) run.end_writing(over);
            // As long as somebody reads an older commit, a store that has failed stays so.
            if (err == error.Failed) run.end_readers(over);
            // The next life then finds in the files what the disk does not have.
            if (fault == 0 and random.boolean()) run.is_over = true;
        };
    }

    fn op_idle(run: *Run, over: Io) !void {
        const random = run.prng.random();
        assert(run.writing == null);
        assert(!run.store.writing);
        switch (random.uintLessThan(u32, 100)) {
            0...59 => try run.begin_writing(over),
            60...69 => try run.store.checkpoint(over),
            70...81 => if (run.readers_count < readers_max) {
                const snapshot = try run.store.begin_read(over);
                run.readers[run.readers_count] = .{
                    .snapshot = snapshot,
                    .pages = try run.pages.clone(gpa),
                };
                run.readers_count += 1;
            },
            82...95 => if (run.readers_count > 0) {
                const reader = &run.readers[random.uintLessThan(u32, run.readers_count)];
                try check_pages(&reader.snapshot, over, &reader.pages);
                if (random.boolean()) run.end_reader(over, reader);
            },
            else => {
                try audit(&run.store, over, &run.pages);
            },
        }
    }

    fn begin_writing(run: *Run, over: Io) !void {
        assert(run.writing == null);
        const writing = try gpa.create(Writing);
        errdefer gpa.destroy(writing);

        const had_failed = run.store.disk.?.has_failed();
        try run.store.begin_write(&writing.tx, over, .none);
        if (had_failed) run.stats.repairs += 1;
        assert(!run.store.disk.?.failed);
        run.settle_open_end(); // It has not happened, and nothing brings it back.
        writing.pages = try run.pages.clone(gpa);
        writing.count = 0;
        run.writing = writing;
    }

    /// Rolls the transaction back, unless its commit has ended it.
    fn end_writing(run: *Run, over: Io) void {
        const writing = run.writing.?;
        assert(writing.count <= savepoints_max);
        if (writing.tx.state != .done) {
            writing.tx.rollback(over);
            run.stats.rollbacks += 1;
        }
        for (writing.points[0..writing.count]) |*pages| pages.deinit(gpa);
        writing.pages.deinit(gpa);
        gpa.destroy(writing);
        run.writing = null;
        assert(!run.store.writing);
    }

    fn end_reader(run: *Run, over: Io, reader: *Reader) void {
        assert(run.readers_count >= 1);
        reader.snapshot.end(over);
        reader.pages.deinit(gpa);
        run.readers_count -= 1;
        reader.* = run.readers[run.readers_count];
        assert(run.readers_count < readers_max);
    }

    fn end_readers(run: *Run, over: Io) void {
        assert(run.readers_count <= readers_max);
        for (0..run.readers_count) |_| run.end_reader(over, &run.readers[0]);
        assert(run.readers_count == 0);
    }

    fn op_write(run: *Run, over: Io) !void {
        const random = run.prng.random();
        const writing = run.writing.?;
        const tx = &writing.tx;
        assert(tx.state == .open);
        assert(tx.meta.page_count >= meta_page.page_count_min);
        switch (random.uintLessThan(u32, 100)) {
            0...29 => for (0..random.intRangeAtMost(u32, 1, 6)) |_| {
                const has_free = tx.meta.free_count > 0;
                if (!has_free and tx.meta.page_count >= run.options.page_count_max) {
                    const full = fixtures.create(tx, over, run.next_value);
                    try testing.expectError(error.NoSpaceLeft, full);
                    break;
                }
                const id = try fixtures.create(tx, over, run.next_value);
                const old = try writing.pages.fetchPut(gpa, id, run.next_value);
                try testing.expectEqual(null, old); // Nobody else uses the page.
                run.next_value += 1;
            },
            30...59 => if (pick(random, &writing.pages)) |id| {
                try fixtures.put(tx, over, id, run.next_value);
                try writing.pages.put(gpa, id, run.next_value);
                run.next_value += 1;
            },
            60...69 => if (pick(random, &writing.pages)) |id| {
                const value = writing.pages.get(id).?;
                try testing.expectEqual(value, try fixtures.get(tx, over, id));
            },
            70...77 => for (0..random.intRangeAtMost(u32, 1, 5)) |_| {
                const id = pick(random, &writing.pages) orelse break;
                try tx.free(over, id);
                assert(writing.pages.remove(id));
            },
            78...85 => try run.op_savepoint(over),
            86...95 => try run.commit(over),
            else => run.end_writing(over),
        }
    }

    fn op_savepoint(run: *Run, over: Io) !void {
        const random = run.prng.random();
        const writing = run.writing.?;
        assert(writing.count <= savepoints_max);
        if (writing.count < savepoints_max and random.boolean()) {
            const level = try writing.tx.savepoint_begin();
            writing.points[writing.count] = try writing.pages.clone(gpa);
            writing.count += 1;
            assert(level == writing.count);
            return;
        }
        if (writing.count == 0) return;
        const level = random.intRangeAtMost(u32, 1, writing.count);
        const is_back = random.boolean();
        if (is_back) {
            try writing.tx.savepoint_rollback(over, level);
            const pages = try writing.points[level - 1].clone(gpa);
            writing.pages.deinit(gpa);
            writing.pages = pages;
        } else writing.tx.savepoint_release(level);
        const kept = if (is_back) level else level - 1;
        for (writing.points[kept..writing.count]) |*pages| pages.deinit(gpa);
        writing.count = kept;
        assert(writing.tx.points.level() == kept);
    }

    fn commit(run: *Run, over: Io) !void {
        const writing = run.writing.?;
        assert(run.open_end == null);
        for (0..2) |_| { // Some of what will be committed, as the transaction sees it.
            const id = pick(run.prng.random(), &writing.pages) orelse break;
            const value = writing.pages.get(id).?;
            try testing.expectEqual(value, try fixtures.get(&writing.tx, over, id));
        }
        writing.tx.commit(over) catch |err| {
            if (run.disk.is_off() or run.store.disk.?.has_failed()) {
                run.open_end = try writing.pages.clone(gpa);
                run.stats.uncertain += 1;
            }
            return err;
        };
        std.mem.swap(Map, &run.pages, &writing.pages);
        run.stats.commits += 1;
        run.end_writing(over);
        assert(run.open_end == null);
    }

    /// Opens one disk that the cut may have left, compares, and returns whether it has the commit
    /// that was open. The store is closed again, and is then one file with the same content.
    fn check_image(run: *Run, name: []const u8, seed: u64) !bool {
        assert(run.writing == null);
        assert(run.disk.cut_after != null);
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        {
            var out = try run.tmp.dir.createDirPathOpen(io, name, .{});
            defer out.close(io);

            const chance: power_cut.Chance = .{
                .source = random,
                .stale = random.boolean(),
                .only = null,
            };
            const loss: power_cut.Loss = switch (random.uintLessThan(u32, 8)) {
                0 => .everything,
                1 => .nothing,
                else => .{ .random = chance },
            };
            try run.disk.survive(io, out, loss);
        }
        var dir = try run.store_dir(name);
        defer dir.close(io);

        run.stats.images += 1;
        if (!fixtures.is_one_file(io, dir)) run.stats.images_with_log += 1;
        var store: Store = undefined;
        try store.open(io, gpa, dir, fixtures.name, run.options);
        const is_open_end = !try holds(&store, &run.pages);
        if (is_open_end and run.open_end == null) return error.LostCommit;
        const expected = if (is_open_end) &run.open_end.? else &run.pages;
        if (is_open_end) run.stats.came_true += 1;
        {
            defer store.close(io);

            try audit(&store, io, expected);
        }
        try store.open(io, gpa, dir, fixtures.name, run.options);
        defer store.close(io);

        try audit(&store, io, expected);
        return is_open_end;
    }
};

fn pick(random: std.Random, pages: *const Map) ?u32 {
    const count = pages.count();
    if (count == 0) return null;
    // The order of a hash map is the same for the same ids put in the same way.
    var it = pages.keyIterator();
    for (0..random.uintLessThan(u32, count)) |_| _ = it.next();
    const id = it.next().?.*;
    assert(id >= store_mod.page_id_first);
    assert(pages.contains(id));
    return id;
}

/// True when the last commit of `store` has just what `pages` says.
fn holds(store: *Store, pages: *const Map) !bool {
    var snapshot = try store.begin_read(io);
    defer snapshot.end(io);

    assert(snapshot.lsn == store.snapshots.next);
    assert(!store.writing);
    if (try used_count(&snapshot) != pages.count()) return false;
    var it = pages.iterator();
    while (it.next()) |entry| {
        const value = fixtures.see(&snapshot, io, entry.key_ptr.*) catch return false;
        if (value != entry.value_ptr.*) return false;
    }
    return true;
}

fn used_count(snapshot: *const store_mod.Snapshot) !u32 {
    const view = try snapshot.read(io, @backingInt(meta_page.id));
    defer snapshot.release(io, view);

    const meta = try meta_page.Meta.decode(view.bytes);
    assert(meta.page_count >= meta_page.page_count_min);
    assert(meta.free_count <= meta.page_count - meta_page.page_count_min);
    return meta.page_count - meta_page.page_count_min - meta.free_count;
}

fn check_pages(snapshot: *const store_mod.Snapshot, over: Io, pages: *const Map) !void {
    assert(snapshot.lsn <= snapshot.store.committed);
    var it = pages.iterator();
    while (it.next()) |entry| {
        assert(entry.key_ptr.* >= store_mod.page_id_first);
        const seen = try fixtures.see(snapshot, over, entry.key_ptr.*);
        try testing.expectEqual(entry.value_ptr.*, seen);
    }
}

/// Every page of the last commit is as `pages` says, and every other one is free, once.
pub fn audit(store: *Store, over: Io, pages: *const Map) !void {
    var snapshot = try store.begin_read(over);
    defer snapshot.end(over);

    try check_pages(&snapshot, over, pages);
    const view = try snapshot.read(over, @backingInt(meta_page.id));
    defer snapshot.release(over, view);

    const meta = try meta_page.Meta.decode(view.bytes);
    assert(snapshot.lsn == store.snapshots.next);
    assert(meta.free_count < meta.page_count);
    const seen = try gpa.alloc(bool, meta.page_count);
    defer gpa.free(seen);

    @memset(seen, false);
    var next = meta.free_head;
    var count: u32 = 0;
    for (0..meta.free_count + 1) |_| {
        const head = next orelse break;
        const page = try snapshot.read(over, @backingInt(head));
        defer snapshot.release(over, page);

        const trunk = try freelist.decode_trunk(page.bytes, head);
        try note_free(seen, pages, head);
        for (0..trunk.count) |slot| {
            try note_free(seen, pages, freelist.trunk_entry(page.bytes, @intCast(slot)));
        }
        count += 1 + trunk.count;
        next = trunk.next;
    }
    try testing.expectEqual(meta.free_count, count);
    const used = meta.page_count - meta_page.page_count_min - count;
    try testing.expectEqual(pages.count(), used);
}

fn note_free(seen: []bool, pages: *const Map, id: header.Id) !void {
    const index = @backingInt(id);
    assert(seen.len >= meta_page.page_count_min);
    assert(pages.count() <= seen.len);
    try testing.expect(index >= store_mod.page_id_first);
    try testing.expect(index < seen.len);
    try testing.expect(!seen[index]);
    try testing.expect(pages.get(index) == null);
    seen[index] = true;
}
