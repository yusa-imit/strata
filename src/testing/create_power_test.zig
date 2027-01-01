//! Power cuts while a store is created and gets its first commit, at every change of the disk: the
//! next `open` always gets a store, and it has the commit if that was acknowledged.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("fault_io.zig");
const pages = @import("../store/store_fixtures.zig");
const power_cut = @import("power_cut.zig");

const io = testing.io;
const gpa = testing.allocator;

/// More than a new store with one commit makes.
const changes_max: u32 = 60;
/// States of the disk after each cut that are looked at.
const images_per_cut: u32 = 24;

test "power cut: a store that is new can always be opened" {
    try expect_always_open(.missing);
}

test "power cut: a store in an empty file can always be opened if nothing old shows up" {
    try expect_always_open(.empty);
}

/// What was there before the store.
const Before = enum { missing, empty };

fn expect_always_open(before: Before) !void {
    assert(changes_max > images_per_cut);
    var cut: u32 = 0;
    while (cut < changes_max) : (cut += 1) {
        errdefer std.log.err("cut at change {d}", .{cut});
        if (!try cut_at(before, cut)) break;
    } else return error.TestUnexpectedResult; // The commit never got through.
    try testing.expect(cut >= 10);
}

/// False when all was through before the power went.
fn cut_at(before: Before, cut: u32) !bool {
    assert(cut < changes_max);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var dir = try tmp.dir.createDirPathOpen(io, "db", .{ .open_options = .{ .iterate = true } });
    defer dir.close(io);

    if (before == .empty) try dir.writeFile(io, .{ .sub_path = pages.name, .data = "" });

    var disk: power_cut.Disk = undefined;
    power_cut.Disk.init(&disk, gpa);
    defer disk.deinit();

    try disk.adopt(io, dir, "image");
    var fio: fault_io.FaultIo = undefined;
    const none: fault_io.Plan = .{ .write = .none, .read = .none, .after_calls = 0, .disk = &disk };
    fault_io.FaultIo.init(&fio, io, none);
    disk.cut_after = cut;
    const is_through = if (commit(fio.io(), dir)) true else |_| false;
    assert(is_through or disk.is_off());
    assert(disk.calls >= cut or !disk.is_off());

    var prng: std.Random.DefaultPrng = .init(cut);
    for (0..images_per_cut) |round| {
        errdefer std.log.err("image {d}", .{round});
        var name: [8]u8 = undefined;
        const text = try std.fmt.bufPrint(&name, "{d}", .{round});
        var out = try tmp.dir.createDirPathOpen(io, text, .{});
        defer out.close(io);

        try disk.survive(io, out, switch (round) {
            0 => .everything,
            1 => .nothing,
            else => .{ .random = .{
                .source = prng.random(),
                .stale = before == .missing and round % 2 == 0,
                .only = null,
            } },
        });
        var image = try out.openDir(io, "image", .{ .iterate = true });
        defer image.close(io);

        try look(image, is_through);
    }
    return disk.is_off();
}

fn small() pages.Options {
    var options = pages.small;
    options.sync_policy = .fsync;
    options.page_size = 4096; // Of several sectors, and each has a fate of its own.
    assert(options.create);
    assert(options.page_size > power_cut.sector_size);
    return options;
}

/// Creates the store, commits, and closes it.
fn commit(over: Io, dir: Io.Dir) !void {
    var store: pages.Store = undefined;
    try store.open(over, gpa, dir, pages.name, small());
    defer store.close(over);

    var tx: pages.Transaction = undefined;
    try pages.begin(&store, over, &tx);
    errdefer tx.rollback(over);
    assert(try pages.create(&tx, over, 1) == pages.page_id_first);
    try tx.commit(over);
    assert(store.disk != null);
}

fn look(dir: Io.Dir, is_through: bool) !void {
    comptime assert(pages.page_id_first >= 2); // Page 0 and the meta page are the store's.
    var store: pages.Store = undefined;
    try store.open(io, gpa, dir, pages.name, small());
    defer store.close(io);

    const count = count: {
        var snapshot = try store.begin_read(io);
        defer snapshot.end(io);
        break :count (try snapshot.read_meta(io)).page_count;
    };
    assert(count >= pages.page_id_first);
    if (count > pages.page_id_first) {
        try testing.expectEqual(1, try pages.last(&store, io, pages.page_id_first));
    } else try testing.expect(!is_through);
}
