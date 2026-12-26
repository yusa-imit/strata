//! Random lives of a store with kills, failing syncs, full disks and power cuts, compared with a
//! model (`store_power_fixtures.zig`). The counts at the end make sure that all of it happened.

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

const seeds: u32 = 24;

test "store power cut: the last commit is there, whatever part of the rest got through" {
    var total: fixtures.Stats = .{};
    for (1..seeds + 1) |seed| {
        var run: fixtures.Run = undefined;
        try run.init(seed);
        errdefer std.log.err("seed {d}, round {d}, op {d}", .{ seed, run.base, run.ops });
        for (0..fixtures.rounds) |_| try run.round();
        total.add(run.stats);
        run.deinit();
    }
    assert(total.images >= seeds * fixtures.rounds);
    errdefer std.log.err("{any}", .{total});
    inline for (@typeInfo(fixtures.Stats).@"struct".field_names) |name| {
        try testing.expect(@field(total, name) >= 5);
    }
}

/// Changes to the disk that a process makes which opens a store and commits once, at most.
const changes_max: u32 = 40;

test "store power cut: what a close has left is not believed when its sync failed" {
    for (0..5) |failing| { // The syncs of a close, one after the other.
        var cut: u32 = 0;
        while (cut < changes_max) : (cut += 1) {
            errdefer std.log.err("sync {d} failed, cut at change {d}", .{ failing, cut });
            if (!try is_cut_survived(@intCast(failing), cut)) break;
        } else return error.TestUnexpectedResult; // The second process never got through.
        try testing.expect(cut >= 10);
    }
}

/// One process commits, and sync number `failing` of its `close` fails. The next one opens the
/// store and commits, until the power goes at change `cut`, which takes all that was not synced.
/// False when that process was through before.
fn is_cut_survived(failing: u32, cut: u32) !bool {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var dir = try tmp.dir.createDirPathOpen(io, "db", .{ .open_options = .{ .iterate = true } });
    defer dir.close(io);

    var disk: power_cut.Disk = undefined;
    power_cut.Disk.init(&disk, gpa);
    defer disk.deinit();

    try disk.adopt(io, dir, "image");
    var fio: fault_io.FaultIo = undefined;
    const none: fault_io.Plan = .{ .write = .none, .read = .none, .after_calls = 0, .disk = &disk };
    fault_io.FaultIo.init(&fio, io, none);
    const over = fio.io();
    var options = pages.small;
    options.sync_policy = .fsync;
    var store: pages.Store = undefined;
    try store.open(over, gpa, dir, pages.name, options);
    try put(&store, over, 1);
    fio.plan.sync_fail_after = fio.sync_calls + failing;
    store.close(over);
    fio.plan.sync_fail_after = null;

    disk.cut_after = disk.calls + cut;
    var acknowledged: u64 = 1;
    if (store.open(over, gpa, dir, pages.name, options)) |_| {
        if (put(&store, over, 2)) |_| acknowledged = 2 else |_| assert(disk.is_off());
        const was_off = disk.is_off();
        disk.cut_after = @min(disk.cut_after.?, disk.calls); // `close` gets nothing through.
        store.close(over);
        if (!was_off) return false;
    } else |_| assert(disk.is_off());
    try disk.survive(io, tmp.dir, .everything);
    var image = try tmp.dir.openDir(io, "image", .{ .iterate = true });
    defer image.close(io);

    try store.open(io, gpa, image, pages.name, options);
    defer store.close(io);

    const found = try pages.last(&store, io, 2);
    try testing.expect(found == acknowledged or found == acknowledged + 1);
    return true;
}

/// Commits `value` on the only page, which `value` 1 creates.
fn put(store: *pages.Store, over: Io, value: u64) !void {
    assert(value >= 1);
    var tx: pages.Transaction = undefined;
    try pages.begin(store, over, &tx);
    errdefer tx.rollback(over);

    if (value == 1) assert(try pages.create(&tx, over, value) == 2) else {
        try pages.put(&tx, over, 2, value);
    }
    try tx.commit(over);
}
