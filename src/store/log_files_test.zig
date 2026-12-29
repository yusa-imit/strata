//! Contract tests of `log_files.zig`: how many handles there are, and that a store can have a log
//! of more segments than its process may have open files.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const testing = std.testing;
const fixtures = @import("store_fixtures.zig");
const log_files = @import("log_files.zig");
const LogFiles = log_files.LogFiles;
const segment = @import("../wal/segment.zig");
const Store = fixtures.Store;
const Transaction = @import("transaction.zig").Transaction;

const gpa = testing.allocator;
const io = testing.io;

/// Segments of 100 bytes. The byte at an LSN is the lowest one of the LSN.
const Segments = struct {
    const size = 100;
    const count = log_files.slots_max + 6;

    fn write(dir: std.Io.Dir, files: *LogFiles) !void {
        for (1..count + 1) |index| {
            const first_lsn = index * size;
            var bytes: [segment.segment_header_size + size]u8 = @splat(0);
            for (bytes[segment.segment_header_size..], first_lsn..) |*byte, lsn| {
                byte.* = @truncate(lsn);
            }
            var name: [segment.name_size]u8 = @splat(0);
            segment.format_name(@intCast(index), &name);
            try dir.writeFile(io, .{ .sub_path = &name, .data = &bytes });
            try files.add(gpa, dir, @intCast(index), first_lsn);
        }
        assert(files.newest() == count);
        assert(open_count(files) == 0);
    }

    fn expect(hold: *const log_files.Hold, lsn: u64) !void {
        assert(lsn >= size);
        assert(lsn < (count + 1) * size);
        var byte: [1]u8 = undefined;
        try hold.read(io, &byte);
        try testing.expectEqual(@as(u8, @truncate(lsn)), byte[0]);
    }

    fn open_count(files: *const LogFiles) usize {
        var open: usize = 0;
        for (&files.slots) |*slot| open += @intFromBool(slot.* != null);
        assert(open <= log_files.slots_max);
        assert(open <= count);
        return open;
    }
};

test "log files: only the handles of the last reads stay open" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var files: LogFiles = .empty;
    defer files.deinit(io, gpa);
    try Segments.write(tmp.dir, &files);

    for (0..3) |round| for (1..Segments.count + 1) |index| {
        const lsn = index * Segments.size + round * 49;
        const hold = try files.acquire(io, lsn);
        defer files.release(io, hold);
        try testing.expect(!hold.is_own);
        try Segments.expect(&hold, lsn);
        try testing.expectEqual(
            if (round == 0) @min(index, log_files.slots_max) else log_files.slots_max,
            Segments.open_count(&files),
        );
    };

    // More reads at once than there are slots, and all of them go on when their segments go.
    var holds: [Segments.count]log_files.Hold = undefined;
    for (&holds, 1..) |*hold, index| {
        hold.* = try files.acquire(io, index * Segments.size + 7);
        try testing.expectEqual(index > log_files.slots_max, hold.is_own);
    }
    const again = try files.acquire(io, Segments.size);
    try testing.expect(!again.is_own);
    files.release(io, again);
    files.forget(io, 5 * Segments.size + 50);
    try testing.expectEqual(Segments.count - 4, files.live.items.len);
    try testing.expectEqual(5 * Segments.size, files.live.items[0].first_lsn);
    files.forget(io, null);
    try testing.expectEqual(0, files.newest());
    for (&holds, 1..) |*hold, index| {
        try Segments.expect(hold, index * Segments.size + 7);
        files.release(io, hold.*);
    }
    try testing.expectEqual(0, Segments.open_count(&files));
}

test "log files: the log of a transaction has more segments than the process has open files" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const files_max = 100;
    const limit = try std.posix.getrlimit(.NOFILE);
    try std.posix.setrlimit(.NOFILE, .{ .cur = files_max, .max = limit.max });
    defer std.posix.setrlimit(.NOFILE, limit) catch |err| std.log.err("{t}", .{err});
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var store: Store = undefined;
    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.patient());
    var ids: [200]u32 = undefined;
    var tx: Transaction = undefined;
    try fixtures.begin(&store, io, &tx);
    for (&ids, 0..) |*id, index| id.* = try fixtures.create(&tx, io, index);
    try tx.commit(io);

    // An old reader looks for the first versions, in the first segments.
    var snapshot = try store.begin_read(io);
    try fixtures.begin(&store, io, &tx);
    for (1..12) |round| for (ids, 0..) |id, index| {
        const before = if (round == 1) index else (round - 1) * 1000 + index;
        try testing.expectEqual(before, try fixtures.get(&tx, io, id));
        try fixtures.put(&tx, io, id, round * 1000 + index);
        try testing.expectEqual(index, try fixtures.see(&snapshot, io, id));
    };
    try testing.expect(store.disk.?.files.live.items.len > files_max);
    snapshot.end(io);
    try tx.commit(io);
    // As a process that stops: the next one reads all of the log.
    store.disk.?.close(io, gpa);
    store.deinit_memory();

    try store.open(io, gpa, tmp.dir, fixtures.name, fixtures.patient());
    defer store.close(io);
    for (ids, 0..) |id, index| {
        try testing.expectEqual(11 * 1000 + index, try fixtures.last(&store, io, id));
    }
}
