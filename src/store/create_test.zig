//! Contract tests of the creation of a store: the name it has meanwhile, what is left of an earlier
//! try, and what is there already.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;
const fault_io = @import("../testing/fault_io.zig");
const fixtures = @import("store_fixtures.zig");
const new_suffix = @import("open.zig").new_suffix;
const Store = fixtures.Store;
const Transaction = @import("transaction.zig").Transaction;

const gpa = testing.allocator;
const io = testing.io;
const new_name = fixtures.name ++ new_suffix;

/// Opens `name`, commits a page, and reads it after another `open`.
fn expect_store(dir: Io.Dir, name: []const u8) !void {
    assert(name.len >= 1);
    var options = fixtures.small;
    options.sync_policy = .fsync;
    assert(options.create);
    var store: Store = undefined;
    try store.open(io, gpa, dir, name, options);
    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    const id = try fixtures.create(&tx, io, 7);
    try tx.commit(io);
    store.close(io);

    options.create = false;
    try store.open(io, gpa, dir, name, options);
    defer store.close(io);

    try testing.expectEqual(7, try fixtures.last(&store, io, id));
}

fn expect_missing(dir: Io.Dir, name: []const u8) !void {
    assert(name.len >= 1);
    assert(!std.mem.endsWith(u8, name, "/"));
    try testing.expectError(error.FileNotFound, dir.access(io, name, .{}));
}

test "create: what an earlier try has left is begun anew" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const left: [5000]u8 = @splat(0xA5);
    try tmp.dir.writeFile(io, .{ .sub_path = new_name, .data = &left });
    try expect_store(tmp.dir, fixtures.name);
    try expect_missing(tmp.dir, new_name);
}

test "create: a store that somebody else is creating is WouldBlock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const other = try tmp.dir.createFile(io, new_name, .{ .read = true, .lock = .exclusive });
    defer other.close(io);

    var store: Store = undefined;
    const result = store.open(io, gpa, tmp.dir, fixtures.name, fixtures.small);
    try testing.expectError(error.WouldBlock, result);
    try tmp.dir.access(io, new_name, .{}); // It is theirs.
    try expect_missing(tmp.dir, fixtures.name);
}

test "create: a sync that fails leaves nothing in the way" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var options = fixtures.small;
    options.sync_policy = .fsync;
    for (0..16) |syncs| {
        var fio: fault_io.FaultIo = undefined;
        fault_io.FaultIo.init(&fio, io, .{
            .write = .none,
            .read = .none,
            .after_calls = 0,
            .sync_fail_after = @intCast(syncs),
        });
        var store: Store = undefined;
        if (store.open(fio.io(), gpa, tmp.dir, fixtures.name, options)) |_| {
            store.close(io);
            try testing.expect(syncs >= 3);
            break;
        } else |err| try testing.expectEqual(error.InputOutput, err);
        try expect_missing(tmp.dir, new_name);
    } else return error.TestUnexpectedResult; // It never got through.
    try expect_store(tmp.dir, fixtures.name);
}

test "create: an empty file stays the file it is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = fixtures.name, .data = "" });
    const before = try tmp.dir.statFile(io, fixtures.name, .{});
    try expect_store(tmp.dir, fixtures.name);
    const after = try tmp.dir.statFile(io, fixtures.name, .{});
    try testing.expectEqual(before.inode, after.inode);
    try expect_missing(tmp.dir, new_name);
}

test "create: a link to a file that is not there stays a link" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // It needs a right there.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.symLink(io, "elsewhere", fixtures.name, .{});
    try expect_store(tmp.dir, fixtures.name);
    const link = try tmp.dir.statFile(io, fixtures.name, .{ .follow_symlinks = false });
    try testing.expectEqual(.sym_link, link.kind);
    try tmp.dir.access(io, "elsewhere", .{});
}
