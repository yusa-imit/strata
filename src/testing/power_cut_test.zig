//! Tests for `power_cut.zig` and the `Plan.disk` hooks of `FaultIo`: what one sync promises,
//! what an outcome may hold, and that nothing happens once the power is off. Files are written
//! through the wrapped `Io` on a tmpDir; outcomes are read back through the inner `Io`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("fault_io.zig");
const power_cut = @import("power_cut.zig");

const Disk = power_cut.Disk;
const FaultIo = fault_io.FaultIo;
const Loss = power_cut.Loss;

const io = testing.io;
const sector = power_cut.sector_size;
const file_len: u32 = 4 * sector;

/// A directory `live` whose changes the model sees; initialised in place.
const Case = struct {
    tmp: testing.TmpDir,
    live: Io.Dir,
    disk: Disk,
    fio: FaultIo,

    fn init(case: *Case) !void {
        case.tmp = testing.tmpDir(.{ .iterate = true });
        case.live = try case.tmp.dir.createDirPathOpen(io, "live", .{
            .open_options = .{ .iterate = true },
        });
        Disk.init(&case.disk, testing.allocator);
        FaultIo.init(&case.fio, io, .{
            .write = .none,
            .read = .none,
            .after_calls = 0,
            .disk = &case.disk,
        });
        assert(case.fio.plan.disk == &case.disk);
        assert(!case.disk.is_off());
    }

    fn deinit(case: *Case) void {
        assert(case.fio.plan.disk == &case.disk);
        assert(!case.disk.out_of_memory);
        case.disk.deinit();
        case.live.close(io);
        case.tmp.cleanup();
    }

    /// `name`, synced with its directory entry, `file_len` bytes of `byte`, then adopted.
    fn adopt_file(case: *Case, name: []const u8, byte: u8) !Io.File {
        assert(name.len >= 1);
        assert(case.disk.directories.items.len == 0);
        const bytes: [file_len]u8 = @splat(byte);
        try case.live.writeFile(io, .{ .sub_path = name, .data = &bytes });
        try case.disk.adopt(io, case.live, "data");
        return case.live.openFile(case.fio.io(), name, .{ .mode = .read_write });
    }

    /// One outcome of a cut now, in a fresh directory; the caller closes it.
    fn outcome(case: *Case, path: []const u8, loss: Loss) !Io.Dir {
        assert(path.len >= 1);
        assert(!case.disk.out_of_memory);
        var out = try case.tmp.dir.createDirPathOpen(io, path, .{});
        defer out.close(io);

        try case.disk.survive(io, out, loss);
        return out.openDir(io, "data", .{});
    }
};

fn expect_sectors(dir: Io.Dir, name: []const u8, expected: []const u8) !void {
    assert(name.len >= 1);
    assert(expected.len <= 16);
    var bytes: [16 * sector]u8 = undefined;
    const read = try dir.readFile(io, name, &bytes);
    try testing.expectEqual(expected.len * sector, read.len);
    for (expected, 0..) |byte, index| {
        for (read[index * sector ..][0..sector]) |actual| try testing.expectEqual(byte, actual);
    }
}

test "power_cut: a synced write survives every outcome, an unsynced one only some" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const file = try case.adopt_file("a", 'a');
    defer file.close(io);

    const wrapped = case.fio.io();
    const b: [sector]u8 = @splat('b');
    const c: [sector]u8 = @splat('c');
    try file.writePositionalAll(wrapped, &b, 0);
    try file.sync(wrapped);
    try file.writePositionalAll(wrapped, &c, sector);

    var lost = try case.outcome("lost", .everything);
    defer lost.close(io);

    try expect_sectors(lost, "a", "baaa");
    var kept = try case.outcome("kept", .nothing);
    defer kept.close(io);

    try expect_sectors(kept, "a", "bcaa");
    try testing.expectEqual(@as(u32, 3), case.disk.calls);
}

test "power_cut: sectors of one write and versions of one sector survive on their own" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const file = try case.adopt_file("a", 'a');
    defer file.close(io);

    const wrapped = case.fio.io();
    const b: [2 * sector]u8 = @splat('b');
    const c: [2 * sector]u8 = @splat('c');
    try file.writePositionalAll(wrapped, &b, sector);
    try file.writePositionalAll(wrapped, &c, sector);

    var prng = std.Random.DefaultPrng.init(7);
    var seen: [3][3]bool = @splat(@splat(false));
    for (0..200) |_| {
        var dir = try case.outcome("out", .{ .random = .{
            .source = prng.random(),
            .stale = false,
            .only = null,
        } });
        defer dir.close(io);

        var bytes: [file_len]u8 = undefined;
        const read = try dir.readFile(io, "a", &bytes);
        try testing.expectEqual(@as(usize, file_len), read.len);
        try testing.expectEqual(@as(u8, 'a'), read[0]);
        try testing.expectEqual(@as(u8, 'a'), read[file_len - 1]);
        for (read[sector..][1..sector]) |byte| try testing.expectEqual(read[sector], byte);
        seen[read[sector] - 'a'][read[2 * sector] - 'a'] = true;
    }
    for (seen) |row| for (row) |pair| try testing.expect(pair); // Every combination happens.
}

test "power_cut: the length and the bytes of an extended file survive on their own" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const file = try case.adopt_file("a", 'a');
    defer file.close(io);

    const wrapped = case.fio.io();
    const b: [sector]u8 = @splat('b');
    try file.setLength(wrapped, file_len + 2 * sector);
    try file.writePositionalAll(wrapped, &b, file_len);

    var prng = std.Random.DefaultPrng.init(11);
    var short: u32 = 0;
    var holes: u32 = 0;
    for (0..200) |_| {
        var dir = try case.outcome("out", .{ .random = .{
            .source = prng.random(),
            .stale = false,
            .only = null,
        } });
        defer dir.close(io);

        var bytes: [file_len + 2 * sector]u8 = undefined;
        const read = try dir.readFile(io, "a", &bytes);
        if (read.len == file_len) {
            short += 1;
            continue;
        }
        try testing.expectEqual(bytes.len, read.len);
        if (read[file_len] == 0) holes += 1; // The length is there and the bytes are not.
    }
    try testing.expect(short >= 1);
    try testing.expect(holes >= 1);
    try testing.expect(short + holes < 200);
}

test "power_cut: names wait for the sync of their directory" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const old = try case.adopt_file("old", 'a');
    defer old.close(io);

    const wrapped = case.fio.io();
    const fresh = try case.live.createFile(wrapped, "new", .{});
    defer fresh.close(io);

    const b: [sector]u8 = @splat('b');
    try fresh.writePositionalAll(wrapped, &b, 0);
    try fresh.sync(wrapped);
    try case.live.deleteFile(wrapped, "old");

    var before = try case.outcome("before", .everything);
    defer before.close(io);

    try expect_sectors(before, "old", "aaaa");
    try testing.expectError(error.FileNotFound, before.statFile(io, "new", .{}));

    const directory: Io.File = .{
        .handle = case.live.handle,
        .flags = .{ .nonblocking = false },
    };
    try directory.sync(wrapped);
    var after = try case.outcome("after", .everything);
    defer after.close(io);

    try expect_sectors(after, "new", "b");
    try testing.expectError(error.FileNotFound, after.statFile(io, "old", .{}));
}

test "power_cut: a file has its old name or its new one" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const old = try case.adopt_file("to", 'a');
    defer old.close(io);

    const wrapped = case.fio.io();
    for ([_]u8{ 'b', 'c' }) |byte| {
        const from = try case.live.createFile(wrapped, "from", .{});
        defer from.close(io);
        const bytes: [sector]u8 = @splat(byte);
        try from.writePositionalAll(wrapped, &bytes, 0);
        try from.sync(wrapped);
        try case.live.rename("from", case.live, "to", wrapped);
    }
    try expect_sectors(case.live, "to", "c");
    var prng = std.Random.DefaultPrng.init(5);
    var seen: std.EnumSet(enum { a, b, c, from }) = .empty;
    for (0..100) |round| {
        var path: [16]u8 = undefined;
        var out = try case.outcome(try std.fmt.bufPrint(&path, "{d}", .{round}), .{
            .random = .{ .source = prng.random(), .stale = false, .only = null },
        });
        defer out.close(io);

        // Never none.
        var first: [1]u8 = undefined;
        const text = try out.readFile(io, "to", &first);
        try testing.expectEqual(1, text.len);
        seen.insert(switch (first[0]) {
            'a' => .a,
            'b' => .b,
            'c' => .c,
            else => return error.TestUnexpectedByte,
        });
        const has_from = if (out.statFile(io, "from", .{})) |_| true else |_| false;
        if (has_from) seen.insert(.from);
        // It was renamed as a whole.
        try testing.expect(!(has_from and first[0] == 'c'));
    }
    try testing.expectEqual(4, seen.count());

    const directory: Io.File = .{
        .handle = case.live.handle,
        .flags = .{ .nonblocking = false },
    };
    try directory.sync(wrapped);
    var after = try case.outcome("after", .everything);
    defer after.close(io);

    try expect_sectors(after, "to", "c");
    try testing.expectError(error.FileNotFound, after.statFile(io, "from", .{}));
}

test "power_cut: a tree is adopted as deep as it goes" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var deep = try case.live.createDirPathOpen(io, "a/b", .{});
    defer deep.close(io);

    const bytes: [sector]u8 = @splat('d');
    try deep.writeFile(io, .{ .sub_path = "deep", .data = &bytes });
    try case.live.createDir(io, "c", .default_dir);
    try case.disk.adopt_tree(io, case.live, "data");
    try testing.expectEqual(4, case.disk.directories.items.len);

    const wrapped = case.fio.io();
    try deep.deleteFile(wrapped, "deep");
    try case.live.deleteDir(wrapped, "c");
    var before = try case.outcome("before", .everything);
    defer before.close(io);

    try expect_sectors(before, "a/b/deep", "d");
    try before.access(io, "c", .{});
    var after = try case.outcome("after", .nothing);
    defer after.close(io);

    try after.access(io, "a/b", .{});
    try testing.expectError(error.FileNotFound, after.access(io, "a/b/deep", .{}));
    try testing.expectError(error.FileNotFound, after.access(io, "c", .{}));
}

test "power_cut: a file that is made anew may have what it had before" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const old = try case.adopt_file("a", 'a');
    old.close(io);

    const wrapped = case.fio.io();
    const file = try case.live.createFile(wrapped, "a", .{});
    defer file.close(io);

    var before = try case.outcome("before", .everything);
    defer before.close(io);

    try expect_sectors(before, "a", "aaaa");
    try file.sync(wrapped);
    var after = try case.outcome("after", .everything);
    defer after.close(io);

    try testing.expectEqual(0, (try after.statFile(io, "a", .{})).size);
}

test "power_cut: from the cut on nothing reaches the files" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const file = try case.adopt_file("a", 'a');
    defer file.close(io);

    const wrapped = case.fio.io();
    const b: [sector]u8 = @splat('b');
    case.disk.cut_after = 1;
    try file.writePositionalAll(wrapped, &b, 0);
    try testing.expect(!case.disk.is_off());
    try testing.expectError(error.InputOutput, file.writePositionalAll(wrapped, &b, sector));
    try testing.expect(case.disk.is_off());

    try testing.expectError(error.InputOutput, file.sync(wrapped));
    try testing.expectError(error.InputOutput, file.setLength(wrapped, sector));
    try testing.expectError(error.NoSpaceLeft, case.live.createFile(wrapped, "new", .{}));
    try testing.expectError(error.AccessDenied, case.live.deleteFile(wrapped, "a"));
    try testing.expectError(error.AccessDenied, case.live.rename("a", case.live, "b", wrapped));
    try expect_sectors(case.live, "a", "baaa");
    var kept = try case.outcome("kept", .nothing);
    defer kept.close(io);

    try expect_sectors(kept, "a", "baaa");
}

test "power_cut: a shortened file is cut or whole, never longer than it was" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const file = try case.adopt_file("a", 'a');
    defer file.close(io);

    const wrapped = case.fio.io();
    try file.setLength(wrapped, sector);
    var kept = try case.outcome("kept", .nothing);
    defer kept.close(io);

    try expect_sectors(kept, "a", "a");
    var lost = try case.outcome("lost", .everything);
    defer lost.close(io);

    try expect_sectors(lost, "a", "aaaa");
}
