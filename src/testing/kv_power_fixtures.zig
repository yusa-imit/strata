//! Fixtures for the power cut tests of `kv.Db` (`kv_power_test.zig`): a `Run` drives the ops of
//! `kv_model_fixtures.zig` over a `FaultIo` that feeds a `power_cut.Disk`, cuts the power at one
//! chosen change, and opens many of the disks the cut may leave. Each of them must
//!   - open;
//!   - hold the model as of the last op that returned, or that plus the whole op in flight;
//!   - have a sound tree and a free list that names no page twice and no page of the tree;
//!   - take new writes that need pages (and, now and then, hold everything after a reopen).
//! The cut may fall anywhere: in an op, a checkpoint, a close, or the recovery after the last
//! cut. Before it, the process may have been killed and started again a few times, which loses
//! nothing by itself but leaves changes that no sync covers yet. One of the disks is the start
//! of the next round. Everything is reproducible from
//! `(page size, seed)`. Test-only; I/O goes through `std.testing.io`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const db_mod = @import("../kv/db.zig");
const freelist = @import("../page/freelist.zig");
const header = @import("../page/header.zig");
const kv_fx = @import("../kv/db_fixtures.zig");
const model_fx = @import("kv_model_fixtures.zig");
const validate_mod = @import("../btree/validate.zig");
const fault_io = @import("fault_io.zig");
const power_cut = @import("power_cut.zig");
const platform = @import("../file/platform.zig");

const Db = kv_fx.Db;
const Disk = power_cut.Disk;
const Id = header.Id;

pub const io = testing.io;
/// Longest value at any page size, in pages: long enough chains that the free list of a 512 B
/// database needs more than one trunk page.
const value_pages_max: u32 = 19;
/// Puts of the longest value made to prove that a disk takes writes that need pages.
const probe_puts: u32 = 3;
/// Keys of the probe start here, past every key of the model.
const probe_key: u32 = 90_000;
/// One image in this many is closed and opened once more.
const reopen_every: u32 = 4;
/// Changes an op makes on the disk, roughly; sizes the range the cut is drawn from.
const changes_per_op: u32 = 5;
/// Changes an open makes at most, roughly.
const changes_open: u32 = 24;
/// The directories of a database: the one of the page file, and the log.
pub const pages_path = kv_fx.sub_path;
pub const log_path = kv_fx.sub_path ++ "/wal";
/// `Db.open` syncs the directory it is given, which needs a handle that can be read.
const open_dir: Io.Dir.CreateDirPathOpenOptions = .{ .open_options = .{ .iterate = true } };

/// Counters that show a run was not vacuous.
pub const Stats = struct {
    images: u32 = 0,
    /// Images that held the op in flight, whole.
    applied: u32 = 0,
    /// Cuts that fell in the open (creation of the state or recovery), and in an op.
    cut_open: u32 = 0,
    cut_op: u32 = 0,
    /// Times the process was killed with the power on.
    kills: u32 = 0,
    committed: u32 = 0,
    checkpoints: u32 = 0,
    reopens: u32 = 0,
    /// The most trunk pages one free list had.
    trunks_max: u32 = 0,

    pub fn add(self: *Stats, other: Stats) void {
        const trunks_max = @max(self.trunks_max, other.trunks_max);
        assert(other.applied <= other.images);
        inline for (@typeInfo(Stats).@"struct".field_names) |name| {
            @field(self, name) += @field(other, name);
        }
        self.trunks_max = trunks_max;
        assert(self.applied <= self.images);
    }
};

/// What `Run.ops` does next; `Script` steps are the same ops with their choices made.
pub const Step = union(enum) {
    /// Writes a value of `len` bytes under key `key`.
    put: struct { key: u32, len: u32 },
    delete: u32,
    checkpoint,
};

/// Ops with their choices made: `setup` on a safe disk, `body` on the one that fails.
pub const Script = struct { setup: []const Step, body: []const Step };

/// How a `Run.script` ended.
pub const Stop = enum {
    /// `body` was over before the change at which the process was to be killed.
    not_killed,
    /// `body` was over before the change at which the power was to be cut.
    finished,
    cut,
};

/// What one round does.
pub const Round = struct {
    /// Random ops between two opens, at most.
    ops: u32,
    /// Times the process is killed and started again before the power is cut, at most.
    kills: u32,
    /// The cut falls among the first changes after an open, so mostly in the recovery.
    early: bool,
    /// Disks checked.
    images: u32,
};

/// Initialised in place: the fault wrapper points at the disk model.
pub const Run = struct {
    /// The ops, the model and the op in flight; its own undo log stays unused.
    ops: model_fx.Run,
    disk: Disk,
    /// Directory that holds the database the round starts from.
    base: u32,
    stats: Stats,

    /// A new, empty database, cleanly closed.
    pub fn init(run: *Run, page_size: u32, seed: u64) !void {
        assert(seed != 0);
        try model_fx.Run.init(&run.ops, page_size, seed);
        errdefer run.ops.deinit();

        try run.size_values(page_size);
        run.base = 0;
        run.stats = .{};
        // Lengths follow the generation (`value_of`): start anywhere in their cycle.
        run.ops.gen_next = run.ops.rng.random().intRangeAtMost(u32, 1, 4096);
        var dir = try run.base_dir();
        defer dir.close(io);

        var db = try run.open_db(io, dir);
        db.close();
        assert(run.ops.model.count() == 0);
    }

    pub fn deinit(run: *Run) void {
        assert(run.stats.applied <= run.stats.images);
        assert(run.ops.pending.len <= model_fx.batch_ops);
        run.ops.deinit();
        run.* = undefined;
    }

    /// Longer values than the model run has, and the buffers and pool that go with them.
    fn size_values(run: *Run, page_size: u32) !void {
        assert(page_size >= 512);
        const options = &run.ops.options;
        options.value_len_max = @min(value_pages_max * page_size, 40_000);
        const entry_max = options.key_len_max + options.value_len_max;
        options.batch_bytes_max = model_fx.batch_ops * entry_max;
        options.pool_frames_max = db_mod.pool_frames_min(options.*) + 32;
        const gpa = testing.allocator;
        run.ops.value_buf = try gpa.realloc(run.ops.value_buf, options.value_len_max);
        assert(run.ops.value_buf.len == options.value_len_max);
    }

    fn base_dir(run: *Run) !Io.Dir {
        assert(run.base <= 1 << 16);
        var path_buf: [16]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "base{d}", .{run.base});
        assert(path.len >= 5);
        return run.ops.tmp.dir.createDirPathOpen(io, path, open_dir);
    }

    /// Opens the database in `dir`: over the fault wrapper with real sync calls, which only
    /// reach the model, and over the plain `Io` without any, because nothing cuts that one.
    fn open_db(run: *Run, over: Io, dir: Io.Dir) !Db {
        assert(run.ops.options.sync_policy == .fsync);
        assert(platform.is_open(dir.handle));
        var options = run.ops.options;
        if (over.userdata == io.userdata) options.sync_policy = .none;
        return Db.open(over, testing.allocator, dir, kv_fx.sub_path, options);
    }

    /// The model of the disk takes the files under `dir` as durable; the power goes off at
    /// change `cut_after`.
    fn power_on(run: *Run, dir: Io.Dir, cut_after: ?u32) !void {
        Disk.init(&run.disk, testing.allocator);
        errdefer run.disk.deinit();

        for ([_][]const u8{ pages_path, log_path }) |path| {
            var files = try dir.openDir(io, path, .{ .iterate = true });
            defer files.close(io);

            try run.disk.adopt(io, files, path);
        }
        run.disk.cut_after = cut_after;
        fault_io.FaultIo.init(&run.ops.fio, io, .{
            .write = .none,
            .read = .none,
            .after_calls = 0,
            .disk = &run.disk,
        });
        assert(!run.disk.is_off());
        assert(run.disk.calls == 0);
    }

    /// One round, from the disk the last one left: ops and kills, a cut, `images` disks checked.
    pub fn round(run: *Run, plan: Round) !void {
        assert(plan.ops >= 1);
        assert(plan.images >= 1);
        const random = run.ops.rng.random();
        var dir = try run.base_dir();
        defer dir.close(io);

        try run.power_on(dir, null);
        defer run.disk.deinit();

        const kills = random.uintAtMost(u32, plan.kills);
        for (0..kills + 1) |n| { // The last stop is the cut; before it, the disk stays on.
            const cut = n == kills;
            const early = plan.early and cut or random.uintLessThan(u32, 4) == 0;
            const span = if (early) changes_open else plan.ops * changes_per_op;
            run.disk.cut_after = run.disk.calls + random.uintLessThan(u32, span);
            try run.drive(dir, plan.ops);
            run.stats.kills += @intFromBool(!cut);
        }
        for (0..plan.images) |_| {
            const seed = random.int(u64);
            errdefer std.log.err("power cut at change {d}, image {x}", .{
                run.disk.calls, seed,
            });
            try run.check_image(.{ .random = .{ .seed = seed, .only = null } });
        }
        try run.keep_image(random.int(u64));
    }

    /// Opens the base through the model and runs ops until the cut or until `ops_n` are done.
    fn drive(run: *Run, dir: Io.Dir, ops_n: u32) !void {
        assert(ops_n >= 1);
        assert(run.disk.cut_after != null);
        const over = run.ops.fio.io();
        var db: ?Db = run.open_db(over, dir) catch |err| {
            if (!run.disk.is_off()) return err; // Nothing cut it: a real failure.
            run.stats.cut_open += 1;
            return;
        };
        defer if (db) |*open| open.close();

        try run.ops.verify(&db.?);
        for (0..ops_n) |_| {
            run.op(&db, over, dir) catch |err| {
                if (!run.disk.is_off()) return err;
                run.stats.cut_op += 1;
                break;
            };
        }
        // Between two ops then: whatever `close` does no longer reaches the disk.
        if (!run.disk.is_off()) run.disk.cut_after = run.disk.calls;
        run.stats.committed = run.ops.stats.committed;
        run.stats.checkpoints = run.ops.stats.checkpoints;
    }

    fn op(run: *Run, db: *?Db, over: Io, dir: Io.Dir) !void {
        assert(db.* != null);
        assert(run.ops.pending.len == 0);
        const roll = run.ops.rng.random().uintLessThan(u32, 100);
        if (roll < 42) return run.ops.op_put(&db.*.?);
        if (roll < 66) return run.ops.op_delete(&db.*.?);
        if (roll < 84) return run.ops.op_batch(&db.*.?);
        if (roll < 86) return run.ops.op_scan(&db.*.?);
        if (roll < 94) return run.ops.op_checkpoint(&db.*.?);
        db.*.?.close(); // Not reported when the power goes off in it; the open then fails.
        db.* = null;
        db.* = try run.open_db(over, dir);
        run.stats.reopens += 1;
        return run.ops.verify(&db.*.?);
    }

    /// Runs `setup` with the power on and `body` twice at most: when `kill` is set, a first time
    /// until the process is killed at that change, and then until the power is cut at change
    /// `cut` of the last run, the open included.
    pub fn script(run: *Run, script_steps: Script, kill: ?u32, cut: u32) !Stop {
        assert(run.ops.pending.len == 0);
        assert(script_steps.body.len >= 1);
        run.base = 1;
        run.ops.model = .empty;
        var dir = try run.base_dir();
        defer dir.close(io);

        {
            var db = try run.open_db(io, dir);
            defer db.close();

            for (script_steps.setup) |step| try run.run_step(&db, step);
        }
        try run.power_on(dir, kill);
        errdefer run.disk.deinit();
        run.base = 0;
        if (kill != null) {
            if (try run.run_body(dir, script_steps.body)) return .not_killed;
        }
        run.disk.cut_after = run.disk.calls + cut;
        return if (try run.run_body(dir, script_steps.body)) .finished else .cut;
    }

    /// Opens the base through the model and runs `body`; false when the disk stopped it.
    fn run_body(run: *Run, dir: Io.Dir, body: []const Step) !bool {
        assert(body.len >= 1);
        assert(!run.disk.is_off());
        var db = run.open_db(run.ops.fio.io(), dir) catch |err| {
            if (!run.disk.is_off()) return err;
            return false;
        };
        defer db.close();

        try run.ops.verify(&db);
        for (body) |step| run.run_step(&db, step) catch |err| {
            if (!run.disk.is_off()) return err;
            return false;
        };
        run.disk.cut_after = run.disk.calls; // The close must not write either.
        return true;
    }

    /// Drops the files and the disk model of the last `script`, and the op it left in flight.
    pub fn script_end(run: *Run) void {
        assert(run.base == 0);
        run.disk.deinit();
        run.ops.pending = .none;
        run.ops.tmp.dir.deleteTree(io, "base1") catch {}; // The tmpDir goes later.
        assert(run.ops.pending.len == 0);
    }

    fn run_step(run: *Run, db: *Db, step: Step) !void {
        assert(run.ops.pending.len == 0);
        var key_buf: [8]u8 = undefined;
        switch (step) {
            .put => |put| {
                const gen = gen_of_len(run.ops.options.value_len_max, put.key, put.len);
                const buf = run.ops.value_buf;
                const value = kv_fx.value_of(buf, @intCast(buf.len), put.key, gen);
                assert(value.len == put.len);
                run.ops.pending.add(put.key, gen);
                try db.put(kv_fx.key_of(&key_buf, put.key), value);
                run.ops.committed();
            },
            .delete => |key| {
                const present = run.ops.model.gens[key] != 0; // Not on a second run of a body.
                run.ops.pending.add(key, 0);
                try testing.expectEqual(present, try db.delete(kv_fx.key_of(&key_buf, key)));
                run.ops.committed();
            },
            .checkpoint => try db.checkpoint(),
        }
        assert(run.ops.pending.len == 0);
    }

    /// What becomes of the changes no sync covered; `only` as in `power_cut.Chance`.
    pub const Outcome = union(enum) {
        everything,
        nothing,
        random: struct { seed: u64, only: ?[]const u8 },
    };

    /// Writes one outcome of the cut under `path`.
    fn write_image(run: *Run, path: []const u8, outcome: Outcome) !Io.Dir {
        assert(path.len >= 1);
        assert(run.disk.is_off() or run.disk.cut_after == run.disk.calls);
        var dir = try run.ops.tmp.dir.createDirPathOpen(io, path, open_dir);
        errdefer dir.close(io);

        switch (outcome) {
            .everything => try run.disk.survive(io, dir, .everything),
            .nothing => try run.disk.survive(io, dir, .nothing),
            .random => |chance| {
                var prng = std.Random.DefaultPrng.init(chance.seed);
                const random = prng.random();
                try run.disk.survive(io, dir, .{ .random = .{
                    .source = random,
                    .stale = random.uintLessThan(u32, 4) == 0,
                    .only = chance.only,
                } });
            },
        }
        return dir;
    }

    /// The next round starts from this outcome.
    fn keep_image(run: *Run, seed: u64) !void {
        var old_buf: [16]u8 = undefined;
        const old = try std.fmt.bufPrint(&old_buf, "base{d}", .{run.base});
        run.base += 1;
        var new_buf: [16]u8 = undefined;
        const new = try std.fmt.bufPrint(&new_buf, "base{d}", .{run.base});
        assert(!std.mem.eql(u8, old, new));
        var dir = try run.write_image(new, .{ .random = .{ .seed = seed, .only = null } });
        dir.close(io);
        try run.ops.tmp.dir.deleteTree(io, old);
    }

    /// Opens one outcome of the cut and holds it to everything the file header lists.
    pub fn check_image(run: *Run, outcome: Outcome) !void {
        const model = run.ops.model;
        const pending = run.ops.pending;
        assert(pending.len <= model_fx.batch_ops);
        assert(model.count() <= model_fx.keys_max);
        defer { // Every image is judged against the same model.
            run.ops.model = model;
            run.ops.pending = pending;
        }
        var dir = try run.write_image("image", outcome);
        defer run.ops.tmp.dir.deleteTree(io, "image") catch {}; // The tmpDir goes later.
        defer dir.close(io);

        {
            var db = try run.open_db(io, dir);
            defer db.close();

            const applied = run.ops.stats.applied;
            try run.ops.verify(&db);
            run.stats.applied += run.ops.stats.applied - applied;
            try run.probe(&db);
            run.stats.trunks_max = @max(run.stats.trunks_max, try check_pages(&db));
        }
        run.stats.images += 1;
        if (run.stats.images % reopen_every != 0) return; // Costs as much as all the rest.
        var db = try run.open_db(io, dir);
        defer db.close();

        try run.ops.verify(&db);
        _ = try check_pages(&db);
    }

    /// Writes that need pages, taken back afterwards.
    fn probe(run: *Run, db: *Db) !void {
        assert(run.ops.pending.len == 0);
        assert(probe_key >= model_fx.keys_max);
        const len = run.ops.options.value_len_max;
        const value = run.ops.value_buf[0..len];
        var key_buf: [8]u8 = undefined;
        for (0..probe_puts) |n| {
            @memset(value, @intCast(n + 1));
            try db.put(kv_fx.key_of(&key_buf, probe_key + @as(u32, @intCast(n))), value);
        }
        for (0..probe_puts) |n| {
            const key = kv_fx.key_of(&key_buf, probe_key + @as(u32, @intCast(n)));
            const got = (try db.get(key)) orelse return error.ModelMismatch;
            try testing.expect(std.mem.allEqual(u8, got, @intCast(n + 1)));
            try testing.expect(try db.delete(key));
        }
        try testing.expect(value.len == len);
    }
};

/// The generation whose value has `len` bytes under key `key` (`kv_fx.value_of`).
fn gen_of_len(value_len_max: u32, key: u32, len: u32) u32 {
    assert(len <= value_len_max);
    assert(key < model_fx.keys_max);
    for (1..@as(usize, value_len_max) + 2) |gen| {
        const got = (@as(u64, key) * 37 + gen * 11) % (@as(u64, value_len_max) + 1);
        if (got == len) return @intCast(gen);
    }
    unreachable; // proof: 11 does not divide any `value_len_max + 1` used here.
}

/// The tree is sound, and the free list names each page once and none of the tree. Written
/// against the page format, not against the manager. Returns the trunk pages of the list.
fn check_pages(db: *Db) !u32 {
    const state = db.state;
    const gpa = testing.allocator;
    const page_count = state.pm.page_count;
    assert(page_count >= 2);
    assert(!state.failed);
    const visited = try gpa.alloc(u8, @divFloor(page_count + 7, 8));
    defer gpa.free(visited);

    @memset(visited, 0);
    try validate_mod.run(&state.pool, io, state.tree.root, visited);
    const page = try gpa.alloc(u8, state.pm.page_size);
    defer gpa.free(page);

    var next = state.pm.freelist_head;
    var trunks: u32 = 0;
    for (0..page_count) |_| {
        const id = next orelse break;
        try mark(visited, page_count, id);
        try state.pm.file.readAtAll(io, page, @as(u64, @backingInt(id)) * page.len);
        const trunk = try freelist.decode_trunk(page, id);
        for (0..trunk.count) |slot| {
            const raw = std.mem.readInt(u32, page[32 + 4 * slot ..][0..4], .little);
            try mark(visited, page_count, @fromBackingInt(raw));
        }
        trunks += 1;
        next = trunk.next;
    }
    try testing.expect(next == null);
    return trunks;
}

fn mark(visited: []u8, page_count: u32, id: Id) !void {
    const raw = @backingInt(id);
    assert(page_count >= 2);
    if (raw == 0 or raw >= page_count) return error.FreeListOutOfRange;
    assert(visited.len * 8 >= page_count);
    const bit = @as(u8, 1) << @intCast(raw % 8);
    if (visited[raw / 8] & bit != 0) return error.PageUsedTwice;
    visited[raw / 8] |= bit;
}
