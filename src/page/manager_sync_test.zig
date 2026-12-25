//! Tests for the order in which `PageManager` publishes growth (ADR-0002 section 7): page 0
//! never names a page whose place in the file no sync has covered, the free list never names a
//! page that page 0 does not, and a failed sync is final. The order is read from a
//! `power_cut.Disk`: what page 0 may hold after a cut at every change.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("../testing/fault_io.zig");
const fx = @import("manager_fixtures.zig");
const header = @import("header.zig");
const power_cut = @import("../testing/power_cut.zig");
const manager = @import("manager.zig");

const Id = header.Id;
const PageManager = manager.PageManager;

const io = testing.io;
const page_size: u32 = 512;
const file_name = "s.db";

fn options() manager.Options {
    assert(header.page_size_valid(page_size));
    assert(fx.page_count_max >= 8);
    return .{
        .page_size = page_size,
        .page_count_max = 64,
        .sync_policy = .fsync,
    };
}

/// Grows, syncs, frees and reuses pages; every path that writes page 0.
fn exercise(pm: *PageManager, over: Io) !void {
    assert(pm.page_count == 1);
    for (0..3) |_| _ = try pm.allocate(over);
    try pm.free(over, @fromBackingInt(2)); // Not named by page 0 yet: syncs first.
    for (0..3) |_| _ = try pm.allocate(over);
    try pm.free(over, @fromBackingInt(3)); // Named already.
    try pm.set_wal_lsn(over, 5);
    _ = try pm.allocate(over);
    try pm.ensure_page_count(over, 12);
    try pm.free(over, @fromBackingInt(11));
    try pm.sync(over);
    assert(pm.count_published == 12);
}

test "manager sync: after a power cut page 0 names no page the file does not hold" {
    var checked: u32 = 0;
    for (0..64) |cut| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var live = try tmp.dir.createDirPathOpen(io, "live", .{
            .open_options = .{ .iterate = true },
        });
        defer live.close(io);

        var pm: PageManager = undefined;
        try PageManager.create(&pm, io, live, file_name, options());
        defer pm.close(io);
        var disk: power_cut.Disk = undefined;
        power_cut.Disk.init(&disk, testing.allocator);
        defer disk.deinit();

        try disk.adopt(io, live, "live");
        disk.cut_after = @intCast(cut);
        var fio: fault_io.FaultIo = undefined;
        fault_io.FaultIo.init(&fio, io, .{
            .write = .none,
            .read = .none,
            .after_calls = 0,
            .disk = &disk,
        });
        const done = if (exercise(&pm, fio.io())) |_| true else |_| false;
        try testing.expect(done or disk.is_off()); // Only the cut stops it.
        for (0..16) |seed| {
            try expect_opens(tmp.dir, &disk, seed);
            checked += 1;
        }
        if (done) break;
    } else return error.TestUnexpectedResult; // `exercise` makes fewer changes than that.
    try testing.expect(checked >= 16 * 16);
}

/// One outcome of the cut opens: `open` checks the head of the free list against the page count
/// and the page count against the length of the file.
fn expect_opens(dir: Io.Dir, disk: *power_cut.Disk, seed: u64) !void {
    assert(disk.directories.items.len == 1);
    assert(!disk.out_of_memory);
    var out = try dir.createDirPathOpen(io, "out", .{});
    defer out.close(io);
    var prng = std.Random.DefaultPrng.init(seed);
    try disk.survive(io, out, .{ .random = .{
        .source = prng.random(),
        .stale = seed % 2 == 0,
        .only = null,
    } });
    var files = try out.openDir(io, "live", .{});
    defer files.close(io);

    var pm: PageManager = undefined;
    try PageManager.open(&pm, io, files, file_name, options());
    defer pm.close(io);

    try testing.expect(try pm.file.length(io) >= @as(u64, pm.page_count) * page_size);
}

test "manager sync: page 0 follows growth with the next sync, and a second file sync" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fio: fault_io.FaultIo = undefined;
    fault_io.FaultIo.init(&fio, io, .{ .write = .none, .read = .none, .after_calls = 0 });
    var pm: PageManager = undefined;
    try PageManager.create(&pm, fio.io(), tmp.dir, file_name, options());
    defer pm.close(io);

    const writes = fio.write_calls;
    const syncs = fio.sync_calls;
    _ = try pm.allocate(fio.io());
    try pm.ensure_page_count(fio.io(), 4);
    try testing.expectEqual(writes, fio.write_calls); // Growth alone writes nothing.
    try pm.sync_writes(fio.io());
    try testing.expectEqual(writes, fio.write_calls);
    try fx.expect_page0_intact(&pm, 1);
    try testing.expectEqual(@as(u32, 4), pm.count_synced);

    try pm.sync(fio.io());
    try testing.expectEqual(writes + 1, fio.write_calls);
    try testing.expectEqual(syncs + 3, fio.sync_calls);
    try fx.expect_page0_intact(&pm, 4);
    try pm.sync(fio.io()); // Nothing grew: one sync, no write.
    try testing.expectEqual(writes + 1, fio.write_calls);
    try testing.expectEqual(syncs + 4, fio.sync_calls);
}

test "manager sync: a failed sync is final, a canceled one is not" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fio: fault_io.FaultIo = undefined;
    fault_io.FaultIo.init(&fio, io, .{ .write = .none, .read = .none, .after_calls = 0 });
    var pm: PageManager = undefined;
    try PageManager.create(&pm, fio.io(), tmp.dir, file_name, options());

    _ = try pm.allocate(fio.io());
    fio.plan.sync_fail_after = fio.sync_calls;
    try testing.expectError(error.InputOutput, pm.sync(fio.io()));
    fio.plan.sync_fail_after = null;
    const syncs = fio.sync_calls;
    try testing.expectError(error.InputOutput, pm.sync(fio.io())); // Not asked again.
    try testing.expectError(error.InputOutput, pm.free(fio.io(), @fromBackingInt(1)));
    try testing.expectEqual(syncs, fio.sync_calls);
    try testing.expectEqual(@as(u32, 1), pm.count_synced);
    pm.close(fio.io());

    try PageManager.open(&pm, io, tmp.dir, file_name, options());
    defer pm.close(io);
    try testing.expectEqual(@as(u32, 1), pm.page_count); // Page 0 never named the page.
}

test "manager sync: a clean close names every page" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pm: PageManager = undefined;
    try PageManager.create(&pm, io, tmp.dir, file_name, options());
    for (1..4) |raw| {
        const id = try pm.allocate(io);
        try testing.expectEqual(@as(Id, @fromBackingInt(@as(u32, @intCast(raw)))), id);
    }
    pm.close(io);
    try PageManager.open(&pm, io, tmp.dir, file_name, options());
    defer pm.close(io);
    try testing.expectEqual(@as(u32, 4), pm.page_count);
}
