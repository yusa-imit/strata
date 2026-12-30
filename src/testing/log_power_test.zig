//! Power cut tests of a log that stands alone, without pages (`TailRule.synced_frames`): a
//! caller appends records, syncs now and then and is told by `commit` what is on the disk. What
//! a cut leaves (`power_cut.zig`) must always open, and hold every record that a `commit`
//! covered, in order and without a hole; records that none covered may be there or not. Some
//! records are appended while a sync runs, as by another thread. Now and then the caller writes a
//! snapshot and lets go of what is before it (`wal/reclaim.zig`), and it does so when a sync has
//! failed. What the records and snapshots stand for is a number, how many records there were. Many
//! of both are longer than a frame may be here, so they are in parts (`wal/long_record.zig`). For a
//! while the disk may also be full. In two of three seeds the writer puts zeros behind the log.
//! Before the cut the process may have been killed and started again a few times, and the cut may
//! fall into the recovery after the last one. One of the disks is the start of the next round.
//! Everything is reproducible from the seed. I/O goes through `std.testing.io`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const file = @import("../file/file.zig");
const fault_io = @import("fault_io.zig");
const power_cut = @import("power_cut.zig");
const frame = @import("../wal/frame.zig");
const long_record = @import("../wal/long_record.zig");
const reader = @import("../wal/reader.zig");
const Reclaim = @import("../wal/reclaim.zig").Reclaim;
const recovery = @import("../wal/recovery.zig");
const segment = @import("../wal/segment.zig");
const writer_mod = @import("../wal/writer.zig");
const platform = @import("../file/platform.zig");

const Disk = power_cut.Disk;
const Writer = writer_mod.Writer;

const io = testing.io;
const gpa = testing.allocator;

const seeds: u32 = 12;
const rounds: u32 = 10;
const ops_max: u32 = 24;
const kills_max: u32 = 2;
const images_per_round: u32 = 24;
/// Changes an op makes on the disk at most, roughly; sizes the range the cut is drawn from.
const changes_per_op: u32 = 3;
/// Changes an open makes at most, roughly.
const changes_open: u32 = 12;
/// Records appended before and after the model has made a file durable, in the same sync.
const overlap_max: u32 = 2;
/// Three sectors and more, so that a record can lose any part of itself.
const record_len_max: u32 = 1700;
/// Most bytes of a record in a frame.
const part_bytes_max: u32 = 600;
/// Bytes of the longest record in the log.
const record_size_max: u32 =
    record_len_max + 3 * (frame.frame_header_size + frame.part_prefix_size);
const segments_max: u32 = 4096;
const segment_bytes_max: u64 = 9000;
/// A frame of a snapshot: how many records there were, its number and that of all its frames,
/// three `u32`, then filler.
const snapshot_type: frame.Type = @fromBackingInt(128);
const snapshot_frames_max: u32 = 9;
/// The directory of the log in the model of the disk.
const log_path = "log";

const Stats = struct {
    images: u32 = 0,
    /// Images that lack a record that was written, but that no `commit` covered.
    short: u32 = 0,
    /// Images in which a later frame got through and an earlier one did not.
    holes: u32 = 0,
    kills: u32 = 0,
    segments: u32 = 0,
    /// Records appended while a sync ran.
    overlapped: u32 = 0,
    /// Snapshots that a checkpoint has made the start of the log, and those after a failed sync.
    snapshots: u32 = 0,
    repairs: u32 = 0,
    /// Failed syncs after which the process ended.
    given_up: u32 = 0,
    /// Images without the first segment.
    reclaimed: u32 = 0,
    /// Images that did not open, because the cut fell into a repair.
    refused: u32 = 0,
    /// Records that a replay has dropped, because the last part of them is not there.
    unfinished: u32 = 0,
    /// Records that a full disk has refused.
    full: u32 = 0,

    fn add(self: *Stats, other: Stats) void {
        const segments = @max(self.segments, other.segments);
        assert(other.short <= other.images);
        inline for (@typeInfo(Stats).@"struct".field_names) |name| {
            @field(self, name) += @field(other, name);
        }
        self.segments = segments;
        assert(self.short <= self.images);
    }
};

/// Initialised in place: the fault wrapper points at the disk model.
const Run = struct {
    tmp: testing.TmpDir,
    prng: std.Random.DefaultPrng,
    disk: Disk,
    fio: fault_io.FaultIo,
    /// The writer while it commits: `overlapped_sync` appends to it.
    committing: ?*Writer,
    /// The sync of `fio`, which `overlapped_sync` stands in front of.
    sync_file: *const fn (?*anyopaque, Io.File) Io.File.SyncError!void,
    /// The length of every record in the log, oldest first; its bytes follow from its number.
    records: std.ArrayList(u32),
    /// So many of them were on the disk, as `commit` or the last open said.
    acknowledged: usize,
    /// A sync has failed, and the snapshot that makes up for it is not complete.
    in_doubt: bool,
    /// How many records the replay that runs has seen.
    replayed: usize,
    /// How many more frames the snapshot has that the replay is in.
    snapshot_rest: u32,
    joiner: long_record.Joiner,
    /// Number of the directory that holds the log the round starts from.
    base: u32,
    /// `Options.zeros_ahead` of all writers.
    zeros_ahead: u32,
    stats: Stats,

    fn init(run: *Run, seed: u64) !void {
        assert(seed != 0);
        run.* = .{
            .tmp = testing.tmpDir(.{ .iterate = true }),
            .prng = .init(seed),
            .disk = undefined,
            .fio = undefined,
            .committing = null,
            .sync_file = undefined,
            .records = .empty,
            .acknowledged = 0,
            .in_doubt = false,
            .replayed = 0,
            .snapshot_rest = 0,
            .joiner = .init(gpa, record_len_max),
            .base = 0,
            .zeros_ahead = ([_]u32{ 0, 700, 5000 })[@intCast(seed % 3)],
            .stats = .{},
        };
        errdefer run.tmp.cleanup();
        var dir = try run.log_dir("base0");
        dir.close(io);
        assert(run.records.items.len == 0);
    }

    fn deinit(run: *Run) void {
        assert(run.acknowledged <= run.records.items.len);
        assert(run.base <= rounds);
        run.joiner.deinit();
        run.records.deinit(gpa);
        run.tmp.cleanup();
        run.* = undefined;
    }

    fn log_dir(run: *Run, name: []const u8) !Io.Dir {
        assert(name.len >= 1);
        assert(name.len <= 16);
        var path_buf: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/" ++ log_path, .{name});
        const iterate: Io.Dir.OpenOptions = .{ .iterate = true };
        return run.tmp.dir.createDirPathOpen(io, path, .{ .open_options = iterate });
    }

    fn base_dir(run: *Run) !Io.Dir {
        assert(run.base <= rounds);
        var name_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "base{d}", .{run.base});
        assert(name.len >= 5);
        return run.log_dir(name);
    }

    /// One round, from the disk the last one left: ops and kills, a cut, then the images.
    fn round(run: *Run) !void {
        const random = run.prng.random();
        assert(run.acknowledged <= run.records.items.len);
        assert(run.base < rounds);
        var dir = try run.base_dir();
        defer dir.close(io);

        Disk.init(&run.disk, gpa);
        defer run.disk.deinit();

        try run.disk.adopt(io, dir, log_path);
        fault_io.FaultIo.init(&run.fio, io, .{
            .write = .none,
            .read = .none,
            .after_calls = 0,
            .disk = &run.disk,
        });
        run.sync_file = run.fio.vtable.fileSync;
        run.fio.vtable.fileSync = overlapped_sync;
        const kills = random.uintAtMost(u32, kills_max);
        for (0..kills + 1) |_| { // The last stop is the cut; before it, the disk stays on.
            const span = if (random.boolean()) changes_open else ops_max * changes_per_op;
            run.disk.cut_after = run.disk.calls + random.uintLessThan(u32, span);
            try run.live(dir);
        }
        run.stats.kills += kills;
        for (0..images_per_round) |_| {
            const seed = random.int(u64);
            errdefer std.log.err("cut at change {d}, image {x}", .{ run.disk.calls, seed });
            if (try run.check_image("image", seed)) |found| try run.check_more("image", found);
            try run.tmp.dir.deleteTree(io, "image");
        }
        run.base += 1;
        var name_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "base{d}", .{run.base});
        const kept = for (0..64) |_| {
            if (try run.check_image(name, random.int(u64))) |found| break found;
            try run.tmp.dir.deleteTree(io, name);
        } else empty: { // A failed sync left a hole in it for good, so its owner begins again.
            assert(run.in_doubt);
            break :empty 0;
        };
        run.records.shrinkRetainingCapacity(kept);
        run.acknowledged = kept; // The model of the disk takes what it starts with as durable.
        run.in_doubt = false;
    }

    /// One life of the process, until the disk fails or it has done enough.
    fn live(run: *Run, dir: Io.Dir) !void {
        const over = run.fio.io();
        assert(!run.disk.is_off());
        assert(run.disk.cut_after != null);
        run.replay(over, dir) catch |err| return run.excuse(err);
        try testing.expectEqual(run.records.items.len, run.replayed); // A kill loses nothing.
        var w: Writer = undefined;
        var writer_options = options(.fsync);
        writer_options.zeros_ahead = run.zeros_ahead;
        writer_options.zeros_after_syncs = 1;
        Writer.init(&w, over, gpa, dir, writer_options) catch |err| return run.excuse(err);
        defer w.deinit(over, gpa);

        run.acknowledged = run.records.items.len; // `init` has made durable what it found,
        run.in_doubt = false; // also after a sync that has failed.
        var segments: Reclaim = .init(&w);
        for (0..ops_max) |_| {
            run.op(&w, &segments, over) catch |err| return run.excuse(err);
            run.stats.segments = @max(run.stats.segments, w.live_count);
            if (run.in_doubt) break;
        }
        run.disk.cut_after = run.disk.calls; // Killed between two ops.
    }

    /// An error is no failure of the test if the disk has caused it.
    fn excuse(run: *const Run, err: anyerror) !void {
        assert(run.disk.cut_after != null);
        assert(err != error.OutOfMemory);
        if (!run.disk.is_off()) return err;
    }

    fn op(run: *Run, w: *Writer, segments: *Reclaim, over: Io) !void {
        const random = run.prng.random();
        assert(run.acknowledged <= run.records.items.len);
        assert(w.durable_lsn <= w.last_lsn);
        if (random.uintLessThan(u32, 8) == 0) {
            const covered = run.records.items.len; // Those of the overlap are not.
            run.committing = w;
            defer run.committing = null;
            try w.commit(over, w.last_lsn);
            run.acknowledged = covered;
            return;
        }
        if (random.uintLessThan(u32, 16) == 0) return run.rewrite(w, segments, over);
        if (random.uintLessThan(u32, 16) == 0) return run.fill_disk(w, over);
        if (random.uintLessThan(u32, 32) != 0) return run.append(w, over);
        run.fio.plan.sync_fail_after = run.fio.sync_calls;
        const result = w.commit(over, w.last_lsn);
        run.fio.plan.sync_fail_after = null;
        result catch |err| {
            if (run.disk.is_off()) return err;
            run.in_doubt = true;
            if (random.boolean()) { // The process ends instead, and the next one has to do.
                run.stats.given_up += 1;
                return;
            }
            try run.rewrite(w, segments, over);
            run.stats.repairs += 1;
        };
        run.in_doubt = false; // There was nothing to sync, or it has been made up for.
    }

    /// Appends until the disk has no room, which it has again afterwards.
    fn fill_disk(run: *Run, w: *Writer, over: Io) !void {
        assert(run.fio.plan.write == .none);
        assert(run.committing == null);
        const random = run.prng.random();
        const wants_segment = random.boolean();
        run.fio.plan.after_calls = run.fio.write_calls;
        if (!wants_segment) run.fio.plan.after_calls += random.uintLessThan(u32, 16);
        run.fio.plan.write = .zero;
        defer run.fio.plan.write = .none;
        if (wants_segment) { // For a snapshot, which is given up then.
            return w.start_segment(over) catch |err| switch (err) {
                error.NoSpaceLeft => if (run.disk.is_off()) return err,
                else => return err,
            };
        }
        for (0..16) |_| {
            run.append(w, over) catch |err| switch (err) {
                error.NoSpaceLeft => {
                    if (run.disk.is_off()) return err; // That is what a create says then.
                    run.stats.full += 1;
                    return;
                },
                else => return err,
            };
        }
        unreachable; // Each append writes at least once.
    }

    /// Writes a snapshot and makes it the start of the log.
    fn rewrite(run: *Run, w: *Writer, segments: *Reclaim, over: Io) !void {
        const random = run.prng.random();
        const covered: u32 = @intCast(run.records.items.len);
        const count = random.intRangeAtMost(u32, 1, snapshot_frames_max);
        assert(run.committing == null);
        try w.start_segment(over);
        var buf: [record_len_max]u8 = @splat(0x5a);
        var first_lsn: frame.Lsn = 0;
        for (0..count) |index| {
            for ([_]u32{ covered, @intCast(index), count }, 0..) |number, at| {
                std.mem.writeInt(u32, buf[at * 4 ..][0..4], number, .little);
            }
            const len = random.intRangeAtMost(u32, 12, record_len_max);
            const slices = [_][]const u8{buf[0..len]};
            const span = try long_record.append(w, over, snapshot_type, &slices, part_bytes_max);
            if (first_lsn == 0) first_lsn = span.first_lsn;
        }
        assert(first_lsn >= frame.lsn_first);
        _ = try segments.checkpoint(over, first_lsn);
        run.acknowledged = covered;
        run.stats.snapshots += 1;
    }

    /// A sync of `fio` during which the writer that commits goes on appending.
    fn overlapped_sync(userdata: ?*anyopaque, synced: Io.File) Io.File.SyncError!void {
        const fio: *fault_io.FaultIo = @ptrCast(@alignCast(userdata));
        const run: *Run = @fieldParentPtr("fio", fio);
        assert(run.fio.vtable.fileSync == overlapped_sync);
        const w = run.committing orelse return run.sync_file(userdata, synced);
        run.overlap(w) catch return error.InputOutput;
        try run.sync_file(userdata, synced);
        run.overlap(w) catch return error.InputOutput;
        assert(run.committing == w);
    }

    fn overlap(run: *Run, w: *Writer) !void {
        assert(w.group.leader_active);
        assert(run.committing == w);
        for (0..run.prng.random().uintAtMost(u32, overlap_max)) |_| {
            // A rotation would wait for the sync, which is one of this thread here.
            const need = record_size_max + frame.synced_size;
            if (w.offset + need > segment_bytes_max) return;
            try run.append(w, run.fio.io());
            run.stats.overlapped += 1;
        }
    }

    fn append(run: *Run, w: *Writer, over: Io) !void {
        const random = run.prng.random();
        assert(run.acknowledged <= run.records.items.len);
        assert(w.durable_lsn <= w.last_lsn);
        const len = random.intRangeAtMost(u32, 4, record_len_max);
        var buf: [record_len_max]u8 = undefined;
        fill(buf[0..len], run.records.items.len);
        try run.records.ensureUnusedCapacity(gpa, 1);
        const slices = [_][]const u8{ buf[0..3], buf[3..len] };
        _ = try long_record.append(w, over, .record, &slices, part_bytes_max);
        run.records.appendAssumeCapacity(len);
    }

    /// Writes one outcome of the cut into directory `name`, opens it and checks what is there.
    /// Returns the number of records, or null if the log does not open and need not.
    fn check_image(run: *Run, name: []const u8, seed: u64) !?usize {
        assert(name.len >= 1);
        assert(run.disk.cut_after != null);
        var prng = std.Random.DefaultPrng.init(seed);
        var dir = try run.log_dir(name);
        defer dir.close(io);

        const out = try run.tmp.dir.openDir(io, name, .{});
        defer out.close(io);

        const chance: power_cut.Chance = .{
            .source = prng.random(),
            .stale = seed & 1 == 0,
            .only = null,
        };
        try run.disk.survive(io, out, .{ .random = chance });
        run.stats.holes += @intFromBool(try has_hole(dir));
        run.replay(io, dir) catch |err| switch (err) {
            error.Corrupted, error.ChecksumMismatch => {
                if (!run.in_doubt) return err;
                run.stats.refused += 1;
                return null;
            },
            else => return err,
        };
        const found = run.replayed;
        const is_whole = if (dir.access(io, "wal-00000001.log", .{})) |_| true else |_| false;
        run.stats.reclaimed += @intFromBool(!is_whole);
        try testing.expect(found >= run.acknowledged);
        run.stats.images += 1;
        run.stats.short += @intFromBool(found < run.records.items.len);
        return found;
    }

    /// The log in directory `name`, which holds `found` records, takes one more.
    fn check_more(run: *Run, name: []const u8, found: usize) !void {
        assert(name.len >= 1);
        assert(found <= run.records.items.len);
        var dir = try run.log_dir(name);
        defer dir.close(io);

        var w: Writer = undefined;
        try Writer.init(&w, io, gpa, dir, options(.none));
        if (found == run.records.items.len) return w.deinit(io, gpa); // The model has no other.
        const len = run.records.items[found];
        var buf: [record_len_max]u8 = undefined;
        fill(buf[0..len], found);
        const slices = [_][]const u8{buf[0..len]};
        const appended = long_record.append(&w, io, .record, &slices, part_bytes_max);
        w.deinit(io, gpa);
        _ = try appended;
        try run.replay(io, dir);
        try testing.expectEqual(found + 1, run.replayed);
    }

    /// Repairs the log in `dir` and compares its records with the model.
    fn replay(run: *Run, over: Io, dir: Io.Dir) !void {
        assert(platform.is_open(dir.handle));
        assert(run.acknowledged <= run.records.items.len);
        run.replayed = 0;
        run.snapshot_rest = 0;
        run.joiner.joined = 0;
        const log_options = segment_options(.synced_frames);
        const start_lsn = try recovery.Recovery.find_start(over, gpa, dir, log_options);
        _ = try recovery.Recovery.replay(over, gpa, dir, .{ .ptr = run, .vtable = &vtable }, .{
            .from_lsn = start_lsn orelse 0,
            .segment_options = log_options,
        });
        run.stats.unfinished += @intFromBool(run.joiner.joined > 0);
        assert(run.replayed <= run.records.items.len);
    }

    const vtable: recovery.Apply.VTable = .{ .apply = apply_fn };

    fn apply_fn(ptr: *anyopaque, _: Io, f: frame.Frame) recovery.ApplyError!void {
        const run: *Run = @ptrCast(@alignCast(ptr));
        assert(f.lsn >= frame.lsn_first);
        // A snapshot without its end is behind everything that it stands for.
        if (f.frame_type == .checkpoint and run.snapshot_rest > 0) return error.Corrupted;
        const was_joined = run.joiner.joined;
        const taken = run.joiner.take(f) catch |err| switch (err) {
            error.OutOfMemory => return error.Failed,
            error.Corrupted, error.RecordTooLong => return error.Corrupted,
        };
        const is_dropped = was_joined > 0 and run.joiner.joined < was_joined and
            (taken == null or taken.?.first_lsn == f.lsn);
        run.stats.unfinished += @intFromBool(is_dropped);
        const record = taken orelse return;
        if (record.frame_type == snapshot_type) return run.apply_snapshot(record.payload);
        run.snapshot_rest = 0;
        const number = run.replayed;
        if (number == run.records.items.len) return error.Corrupted;
        const len = run.records.items[number];
        var expected: [record_len_max]u8 = undefined;
        fill(expected[0..len], number);
        if (!std.mem.eql(u8, expected[0..len], record.payload)) return error.Corrupted;
        run.replayed += 1;
    }

    fn apply_snapshot(run: *Run, payload: []const u8) recovery.ApplyError!void {
        assert(payload.len >= 12);
        assert(run.replayed <= run.records.items.len);
        const covered = std.mem.readInt(u32, payload[0..4], .little);
        const index = std.mem.readInt(u32, payload[4..8], .little);
        const count = std.mem.readInt(u32, payload[8..12], .little);
        if (index > 0 and run.snapshot_rest != count - index) return error.Corrupted;
        run.snapshot_rest = count - index - 1;
        const is_start = run.replayed == 0; // Else it is behind the records that it stands for.
        if (!is_start and covered != run.replayed) return error.Corrupted;
        if (covered > run.records.items.len) return error.Corrupted;
        run.replayed = covered;
    }
};

/// The bytes of record `number`.
fn fill(out: []u8, number: usize) void {
    assert(out.len >= 4);
    assert(out.len <= record_len_max);
    var prng = std.Random.DefaultPrng.init(number);
    prng.random().bytes(out);
}

fn options(policy: file.SyncPolicy) writer_mod.Options {
    assert(segment_bytes_max > record_len_max);
    assert(segments_max >= 1);
    return .{
        .segments_max = segments_max,
        .sync_policy = policy,
        .tail_rule = .synced_frames,
        .segment_bytes_max = segment_bytes_max,
    };
}

fn segment_options(rule: segment.TailRule) segment.Options {
    assert(segments_max >= 1);
    assert(@typeInfo(segment.TailRule).@"enum".field_names.len == 3);
    return .{ .segments_max = segments_max, .sync_policy = .fsync, .tail_rule = rule };
}

/// Whether the rule that takes every intact frame for a proof would refuse the log in `dir`.
fn has_hole(dir: Io.Dir) !bool {
    assert(platform.is_open(dir.handle));
    assert(segment.TailRule.every_frame.proves(.record));
    var rd: reader.Reader = undefined;
    reader.Reader.open(&rd, io, gpa, dir, segment_options(.every_frame)) catch |err| switch (err) {
        error.ChecksumMismatch, error.Corrupted => return true,
        else => return err,
    };
    defer rd.deinit(io, gpa);

    for (0..1 << 20) |_| {
        const found = rd.next(io) catch |err| switch (err) {
            error.TornWrite => return false,
            error.ChecksumMismatch, error.Corrupted => return true,
            else => return err,
        };
        if (found == null) return false;
    }
    unreachable; // No log of this test has so many frames.
}

test "log power: a cut takes no committed record, and the log always opens" {
    var stats: Stats = .{};
    for (0..seeds) |n| {
        var run: Run = undefined;
        try Run.init(&run, 0x7061_0001 + @as(u64, n));
        defer run.deinit();

        errdefer std.log.err("seed {d}, round {d}", .{ n, run.base });
        for (0..rounds) |_| try run.round();
        stats.add(run.stats);
    }
    // The run was no empty one, and the older rule would not have done.
    try testing.expect(stats.short >= stats.images / 10);
    try testing.expect(stats.holes >= stats.images / 50);
    try testing.expect(stats.kills >= seeds);
    try testing.expect(stats.segments >= 3);
    try testing.expect(stats.overlapped >= seeds);
    try testing.expect(stats.snapshots >= seeds);
    try testing.expect(stats.repairs >= seeds / 4);
    try testing.expect(stats.given_up >= seeds / 4);
    try testing.expect(stats.reclaimed >= stats.images / 4);
    try testing.expect(stats.refused <= stats.images / 2);
    try testing.expect(stats.unfinished >= stats.images / 20);
    try testing.expect(stats.full >= seeds);
}
