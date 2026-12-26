//! Power cuts during `Snapshot.copy_to`, at every change it makes to the disk: what is left is the
//! whole copy, or a file that nobody takes for one.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("fault_io.zig");
const pages = @import("../store/store_fixtures.zig");
const power_cut = @import("power_cut.zig");

const io = testing.io;
const gpa = testing.allocator;

const pages_count: u32 = 6;
/// More than a copy of so few pages makes.
const changes_max: u32 = 40;
/// States of the disk after each cut that are looked at.
const images_per_cut: u32 = 24;

const Result = enum { whole, refused, blank, missing };

test "copy power cut: it is whole, or it is refused" {
    var store: pages.Store = undefined;
    try store.open_memory(gpa, pages.small);
    defer store.close(io);

    var tx: pages.Transaction = undefined;
    try pages.begin(&store, io, &tx);
    for (0..pages_count) |value| _ = try pages.create(&tx, io, value);
    try tx.commit(io);

    var seen: std.EnumArray(Result, u32) = .initFill(0);
    var cut: u32 = 0;
    while (cut < changes_max) : (cut += 1) {
        errdefer std.log.err("cut at change {d}", .{cut});
        if (!try cut_at(&store, cut, &seen)) break;
    } else return error.TestUnexpectedResult; // The copy never got through.
    try testing.expect(cut > pages_count);
    for (std.enums.values(Result)) |result| try testing.expect(seen.get(result) >= 1);
}

/// Copies until the power goes at change `cut`, and looks at what may be left. False when the copy
/// was through before; then it must be there, whatever was not synced.
fn cut_at(store: *pages.Store, cut: u32, seen: *std.EnumArray(Result, u32)) !bool {
    assert(cut < changes_max);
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
    disk.cut_after = cut;
    const is_through = if (copy(store, fio.io(), dir)) true else |_| false;
    assert(is_through == !disk.is_off());

    var prng: std.Random.DefaultPrng = .init(cut);
    for (0..images_per_cut) |round| {
        errdefer std.log.err("image {d}", .{round});
        var name: [8]u8 = undefined;
        var out = try tmp.dir.createDirPathOpen(io, try std.fmt.bufPrint(&name, "{d}", .{round}), .{
            .open_options = .{ .iterate = true },
        });
        defer out.close(io);

        try disk.survive(io, out, switch (round) {
            0 => .everything,
            1 => .nothing,
            else => .{ .random = .{
                .source = prng.random(),
                .stale = round % 2 == 0,
                .only = null,
            } },
        });
        var image = try out.openDir(io, "image", .{ .iterate = true });
        defer image.close(io);

        const result = try look(image);
        if (is_through) try testing.expectEqual(.whole, result);
        seen.getPtr(result).* += 1;
    }
    return !is_through;
}

fn copy(store: *pages.Store, over: Io, dir: Io.Dir) !void {
    var snapshot = try store.begin_read(over);
    defer snapshot.end(over);

    assert(snapshot.is_newest(over));
    assert(snapshot.store == store);
    try snapshot.copy_to(over, dir, pages.name, .fsync);
}

fn look(dir: Io.Dir) !Result {
    var options = pages.small;
    assert(options.create);
    assert(options.page_count_max > pages_count);
    options.create = false;
    options.sync_policy = .fsync;
    dir.access(io, pages.name, .{}) catch return .missing;
    var store: pages.Store = undefined;
    store.open(io, gpa, dir, pages.name, options) catch |err| switch (err) {
        error.Corrupted, error.ChecksumMismatch => {
            return if (try is_blank(dir)) .blank else .refused;
        },
        else => return err,
    };
    defer store.close(io);

    for (0..pages_count) |value| {
        const id: u32 = @intCast(pages.page_id_first + value);
        try testing.expectEqual(value, try pages.last(&store, io, id));
    }
    return .whole;
}

/// Nothing had reached the file: the one state in which `Options.create` makes a new store of it.
fn is_blank(dir: Io.Dir) !bool {
    var buffer: [16 * 1024]u8 = undefined;
    const bytes = try dir.readFile(io, pages.name, &buffer);
    assert(bytes.len < buffer.len);
    assert(bytes.len % power_cut.sector_size == 0);
    return std.mem.allEqual(u8, bytes, 0);
}
