//! Tests for `freelist_repair.zig`: which lists `check` accepts, that `rebuild` names exactly
//! the pages that are not in use, and that a power cut in the middle of a rebuild leaves a list
//! that is either refused again or names free pages only.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("../testing/fault_io.zig");
const freelist = @import("freelist.zig");
const header = @import("header.zig");
const manager = @import("manager.zig");
const power_cut = @import("../testing/power_cut.zig");
const repair = @import("freelist_repair.zig");

const Id = header.Id;
const PageManager = manager.PageManager;

const io = testing.io;
const page_size: u32 = 512;
const capacity: u32 = freelist.trunk_capacity(page_size);
const pages_max: u32 = 1024;
const file_name = "f.db";

const Bits = [repair.bitmap_len(pages_max)]u8;

fn id_of(raw: u32) Id {
    assert(raw >= 1);
    assert(raw < pages_max);
    return @fromBackingInt(raw);
}

/// A page file of `count` pages in a fresh tmpDir, with pages `1 ..= freed` on the free list.
const Case = struct {
    tmp: testing.TmpDir,
    dir: Io.Dir,
    pm: PageManager,

    fn init(case: *Case, count: u32, freed: u32) !void {
        assert(freed < count);
        assert(count <= pages_max);
        case.tmp = testing.tmpDir(.{ .iterate = true });
        case.dir = try case.tmp.dir.createDirPathOpen(io, "live", .{
            .open_options = .{ .iterate = true },
        });
        try PageManager.create(&case.pm, io, case.dir, file_name, .{
            .page_size = page_size,
            .page_count_max = pages_max,
            .sync_policy = .fsync,
        });
        try case.pm.ensure_page_count(io, count);
        try case.pm.sync(io);
        for (1..freed + 1) |raw| try case.pm.free(io, id_of(@intCast(raw)));
    }

    fn deinit(case: *Case) void {
        assert(case.pm.page_count >= 1);
        assert(case.pm.page_size == page_size);
        case.pm.close(io);
        case.dir.close(io);
        case.tmp.cleanup();
    }

    fn check(case: *Case, bits: *Bits) !repair.Verdict {
        @memset(bits, 0);
        assert(case.pm.page_count <= pages_max);
        assert(bits.len == repair.bitmap_len(pages_max));
        return repair.check(&case.pm, io, bits[0..repair.bitmap_len(case.pm.page_count)]);
    }

    fn expect_verdict(case: *Case, want: repair.Verdict) !void {
        var bits: Bits = undefined;
        assert(case.pm.page_count >= 2);
        assert(!case.pm.freelist_damaged);
        try testing.expectEqual(want, try case.check(&bits));
    }

    fn read_page(case: *Case, id: Id, page: *[page_size]u8) !void {
        assert(@backingInt(id) < case.pm.page_count);
        assert(page.len == case.pm.page_size);
        try case.pm.file.readAtAll(io, page, @as(u64, page_size) * @backingInt(id));
    }

    fn write_page(case: *Case, id: Id, page: *const [page_size]u8) !void {
        assert(@backingInt(id) < case.pm.page_count);
        assert(page.len == case.pm.page_size);
        try case.pm.file.writeAtAll(io, page, @as(u64, page_size) * @backingInt(id));
    }

    /// Writes a trunk at `id` that names `ids`, sealed: only the walk can tell it is wrong.
    fn write_trunk(case: *Case, id: Id, next: ?Id, ids: []const Id) !void {
        assert(ids.len <= capacity);
        var page: [page_size]u8 = undefined;
        freelist.format_trunk(&page, id, next, 7);
        for (ids, 0..) |entry, slot| freelist.fill_slot(&page, @intCast(slot), entry);
        header.encode(&page, id, .{ .page_type = .free_trunk, .lsn = 7 });
        assert((try freelist.decode_trunk(&page, id)).count == ids.len);
        try case.write_page(id, &page);
    }
};

fn count_bits(bits: []const u8) u32 {
    assert(bits.len >= 1);
    var total: u32 = 0;
    for (bits) |byte| total += @popCount(byte);
    assert(total <= bits.len * 8);
    return total;
}

test "freelist repair: a list written by the manager is sound, whatever its length" {
    for ([_]u32{ 0, 1, 2, capacity, capacity + 1, capacity + 2, 3 * capacity + 5 }) |freed| {
        var case: Case = undefined;
        try case.init(freed + 2, freed);
        defer case.deinit();
        var bits: Bits = undefined;
        try testing.expectEqual(repair.Verdict.sound, try case.check(&bits));
        try testing.expectEqual(freed, count_bits(&bits)); // Each page named once.
    }
}

test "freelist repair: a head that is no trunk, and a half written trunk, are damage" {
    var case: Case = undefined;
    try case.init(8, 4);
    defer case.deinit();
    const head = case.pm.freelist_head.?;
    var page: [page_size]u8 = undefined;
    try case.read_page(head, &page);

    const zeros: [page_size]u8 = @splat(0);
    try case.write_page(head, &zeros); // The trunk never reached the disk.
    try case.expect_verdict(.damaged);

    var torn = page;
    torn[page_size - 1] ^= 1;
    try case.write_page(head, &torn);
    try case.expect_verdict(.damaged);

    var live = page; // What the page held before it was freed.
    header.encode(&live, head, .{ .page_type = @fromBackingInt(17), .lsn = 3 });
    try case.write_page(head, &live);
    try case.expect_verdict(.damaged);

    try case.write_page(head, &page);
    try case.expect_verdict(.sound);
}

test "freelist repair: sealed trunks that name a page twice, or none of the file, are damage" {
    var case: Case = undefined;
    try case.init(12, 0);
    defer case.deinit();
    const a = id_of(3);
    const b = id_of(4);
    case.pm.freelist_head = a;

    try case.write_trunk(a, b, &.{ id_of(5), id_of(6) });
    try case.write_trunk(b, null, &.{ id_of(7), id_of(8) });
    try case.expect_verdict(.sound);
    try case.write_trunk(b, null, &.{ id_of(7), id_of(6) }); // 6 is in trunk `a` as well.
    try case.expect_verdict(.damaged);
    try case.write_trunk(b, null, &.{ id_of(7), id_of(7) }); // Twice in one trunk.
    try case.expect_verdict(.damaged);
    try case.write_trunk(b, null, &.{a}); // A trunk as a free page.
    try case.expect_verdict(.damaged);
    try case.write_trunk(b, a, &.{id_of(7)}); // A cycle.
    try case.expect_verdict(.damaged);
    try case.write_trunk(b, null, &.{id_of(12)}); // Past the end of the file.
    try case.expect_verdict(.damaged);
    try case.write_trunk(b, id_of(900), &.{id_of(7)}); // A next trunk past the end.
    try case.expect_verdict(.damaged);
}

test "freelist repair: a list that names a page the caller marked is damage" {
    var case: Case = undefined;
    try case.init(8, 4);
    defer case.deinit();
    var bits: Bits = @splat(0);
    const used = bits[0..repair.bitmap_len(8)];
    try testing.expect(repair.mark(used, 8, id_of(2)));
    try testing.expect(!repair.mark(used, 8, id_of(2)));
    try testing.expect(!repair.mark(used, 8, id_of(8)));
    try testing.expectEqual(repair.Verdict.damaged, try repair.check(&case.pm, io, used));
}

test "freelist repair: rebuild names exactly the pages not in use, the lowest first" {
    for ([_]u32{ 1, 2, capacity, capacity + 1, capacity + 2, 3 * capacity + 5 }) |free_pages| {
        var case: Case = undefined;
        const count = 2 * free_pages + 2;
        try case.init(count, 1);
        defer case.deinit();
        var used: Bits = @splat(0);
        const bits = used[0..repair.bitmap_len(count)];
        for (0..free_pages) |n| { // Every other page is in use; page 1 is the root.
            try testing.expect(repair.mark(bits, count, id_of(@intCast(2 * n + 1))));
        }
        try testing.expect(repair.mark(bits, count, id_of(count - 1)));

        try testing.expectEqual(free_pages, try repair.rebuild(&case.pm, io, bits, 40));
        try case.expect_verdict(.sound);
        var page: [page_size]u8 = undefined;
        try case.read_page(case.pm.freelist_head.?, &page);
        try testing.expectEqual(@as(u64, 40), header.peek(&page).lsn);
        var got: Bits = @splat(0);
        const given = got[0..repair.bitmap_len(count)];
        for (0..free_pages) |n| {
            const id = try case.pm.allocate(io);
            try testing.expect(repair.mark(given, count, id)); // Never the same page twice.
            const mask = @as(u8, 1) << @intCast(@backingInt(id) % 8);
            try testing.expect(bits[@backingInt(id) / 8] & mask == 0);
            if (n == 0 and free_pages > 1) try testing.expect(@backingInt(id) <= 4);
        }
        try testing.expectEqual(@as(?Id, null), case.pm.freelist_head);
        try testing.expectEqual(count, @backingInt(try case.pm.allocate(io))); // Then it grows.
    }
}

test "freelist repair: rebuild of a full file leaves an empty list" {
    var case: Case = undefined;
    try case.init(4, 1);
    defer case.deinit();
    const used = [_]u8{0b1110};
    try testing.expectEqual(@as(u32, 0), try repair.rebuild(&case.pm, io, &used, 9));
    try testing.expectEqual(@as(?Id, null), case.pm.freelist_head);
    try case.expect_verdict(.sound);
}

test "freelist repair: a power cut in a rebuild never leaves a list that names a used page" {
    const freed = 2 * capacity + 9;
    const count = freed + 40;
    for (0..32) |cut| {
        var case: Case = undefined;
        try case.init(count, freed);
        defer case.deinit();
        var used: Bits = @splat(0); // Pages `1 ..= freed` are free, the rest is in use.
        const bits = used[0..repair.bitmap_len(count)];
        for (freed + 1..count) |raw| {
            try testing.expect(repair.mark(bits, count, id_of(@intCast(raw))));
        }
        var disk: power_cut.Disk = undefined;
        power_cut.Disk.init(&disk, testing.allocator);
        defer disk.deinit();

        try case.pm.sync(io);
        try disk.adopt(io, case.dir, "live");
        disk.cut_after = @intCast(cut);
        var fio: fault_io.FaultIo = undefined;
        fault_io.FaultIo.init(&fio, io, .{
            .write = .none,
            .read = .none,
            .after_calls = 0,
            .disk = &disk,
        });
        const done = if (repair.rebuild(&case.pm, fio.io(), bits, 40)) |_| true else |_| false;
        try testing.expect(done or disk.is_off());
        for (0..24) |seed| try expect_free_only(case.tmp.dir, &disk, seed, freed, done);
        if (done) break;
    } else return error.TestUnexpectedResult; // A rebuild makes fewer changes than that.
}

/// One outcome of the cut: a sound list names pages `1 ..= freed` only, and all of them once
/// the rebuild was done.
fn expect_free_only(
    dir: Io.Dir,
    disk: *power_cut.Disk,
    seed: u64,
    freed: u32,
    done: bool,
) !void {
    assert(freed >= 1);
    assert(freed < pages_max);
    var out = try dir.createDirPathOpen(io, "out", .{});
    defer out.close(io);
    var prng = std.Random.DefaultPrng.init(seed);
    try disk.survive(io, out, .{ .random = .{
        .source = prng.random(),
        .stale = false,
        .only = null,
    } });
    var files = try out.openDir(io, "live", .{});
    defer files.close(io);

    var pm: PageManager = undefined;
    try PageManager.open(&pm, io, files, file_name, .{
        .page_size = page_size,
        .page_count_max = pages_max,
        .sync_policy = .none,
    });
    defer pm.close(io);
    var bits: Bits = @splat(0);
    const seen = bits[0..repair.bitmap_len(pm.page_count)];
    const verdict = try repair.check(&pm, io, seen);
    if (done) try testing.expectEqual(repair.Verdict.sound, verdict);
    if (verdict == .damaged) return; // Refused: the next open rebuilds it again.
    for (freed + 1..pm.page_count) |raw| {
        const mask = @as(u8, 1) << @intCast(raw % 8);
        try testing.expect(seen[raw / 8] & mask == 0);
    }
    if (done) try testing.expectEqual(freed, count_bits(seen));
}
