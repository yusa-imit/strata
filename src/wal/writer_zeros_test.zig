//! Contract tests for `Options.zeros_ahead` of the `Writer`: when zeros are written behind the log
//! and how many, that frames go into them, and that nobody who reads the log notices. That a power
//! cut may leave any part of them is for `testing/log_power_test.zig`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const fault_io = @import("../testing/fault_io.zig");
const frame = @import("frame.zig");
const fx = @import("writer_fixtures.zig");
const rfx = @import("reader_fixtures.zig");
const sfx = @import("segment_fixtures.zig");
const writer_mod = @import("writer.zig");

const Writer = fx.Writer;
const Lsn = fx.Lsn;
const header_size = fx.header_size;

/// A frame of 100 bytes.
const payload_len: usize = 100 - frame.frame_header_size;

fn options(segment_bytes_max: u64, zeros_ahead: u32) writer_mod.Options {
    assert(zeros_ahead > 0);
    var result = fx.options(16, segment_bytes_max, .fsync);
    result.zeros_ahead = zeros_ahead;
    assert(result.zeros_after_syncs == 8);
    assert(result.tail_rule == .every_frame);
    return result;
}

const Log = struct {
    tmp: testing.TmpDir,
    writer: Writer,
    options: writer_mod.Options,
    lsns: [64]Lsn,
    payloads: [64][]const u8,
    count: usize,

    fn init(log: *Log, writer_options: writer_mod.Options) !void {
        log.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer log.tmp.cleanup();
        log.options = writer_options;
        log.count = 0;
        try fx.open_ok(&log.writer, log.tmp.dir, writer_options);
        assert(log.writer.offset == header_size);
    }

    fn deinit(log: *Log) void {
        assert(log.count <= log.lsns.len);
        assert(log.writer.live_count >= 1);
        log.writer.deinit(testing.io, testing.allocator);
        log.tmp.cleanup();
    }

    fn append(log: *Log, len: usize) !void {
        assert(log.count < log.lsns.len);
        const payload = fx.payload_of(log.count, len);
        log.lsns[log.count] = try fx.append_ok(&log.writer, payload);
        log.payloads[log.count] = payload;
        log.count += 1;
        assert(log.writer.last_lsn == log.lsns[log.count - 1]);
    }

    /// A commit of one frame.
    fn commit(log: *Log, len: usize) !void {
        const before = log.count;
        try log.append(len);
        try log.writer.sync(testing.io);
        assert(log.count == before + 1);
        assert(log.writer.durable_lsn == log.writer.last_lsn);
    }

    /// Bytes behind the end of the log in the file of segment `index`.
    fn zeros(log: *Log, index: u32, end: u64) !u64 {
        assert(index <= log.writer.current.index);
        assert(end >= header_size);
        const f = try sfx.raw_open(log.tmp.dir, index);
        defer f.close(testing.io);
        const length = try f.length(testing.io);
        try testing.expect(length >= end);
        var at = end;
        while (at < length) : (at += 1) {
            var byte: [1]u8 = undefined;
            try f.readAtAll(testing.io, &byte, at);
            try testing.expectEqual(0, byte[0]);
        }
        return length - end;
    }

    /// Closes the log, reads all of it, and opens it again.
    fn expect_all(log: *Log) !void {
        assert(log.count > 0);
        const position = log.writer.position();
        log.writer.deinit(testing.io, testing.allocator);
        const segments_max = log.options.segments_max;
        const lsns = log.lsns[0..log.count];
        try fx.expect_log(log.tmp.dir, segments_max, lsns, log.payloads[0..log.count]);
        try fx.open_ok(&log.writer, log.tmp.dir, log.options);
        try testing.expectEqual(position, log.writer.position());
        assert(log.writer.durable_lsn == log.writer.last_lsn);
    }
};

test "writer: zeros go behind the log once eight syncs were small, and the frames into them" {
    var log: Log = undefined;
    try log.init(options(1 << 20, 1000));
    defer log.deinit();

    for (0..8) |_| {
        try log.commit(payload_len);
        try testing.expectEqual(0, try log.zeros(1, log.writer.offset));
    }
    // For the ninth and the ten after it, and then once more.
    for (0..2) |_| {
        for (0..11) |i| {
            try log.commit(payload_len);
            try testing.expectEqual(1000 - 100 * i, try log.zeros(1, log.writer.offset));
        }
    }
    try log.expect_all();
}

test "writer: a log with zeros behind it goes on where its frames end" {
    var log: Log = undefined;
    try log.init(options(1 << 20, 1000));
    defer log.deinit();

    for (0..10) |_| try log.commit(payload_len);
    const end = log.writer.offset;
    try testing.expectEqual(900, try log.zeros(1, end));
    try log.expect_all();
    try testing.expectEqual(end, log.writer.offset);
    try testing.expectEqual(900, try log.zeros(1, end));
    try log.commit(payload_len);
    try testing.expectEqual(800, try log.zeros(1, log.writer.offset));
    try log.expect_all();
}

test "writer: no zeros for large syncs, without syncs and under the policy none" {
    var large: Log = undefined;
    try large.init(options(1 << 20, 1000));
    defer large.deinit();
    for (0..30) |_| {
        for (0..2) |_| try large.append(payload_len);
        try large.writer.sync(testing.io);
        try testing.expectEqual(0, try large.zeros(1, large.writer.offset));
    }
    try large.expect_all();

    var never: Log = undefined;
    try never.init(options(1 << 20, 1000));
    defer never.deinit();
    for (0..40) |_| try never.append(payload_len);
    try testing.expectEqual(0, try never.zeros(1, never.writer.offset));

    var none = options(1 << 20, 1000);
    none.sync_policy = .none;
    var undurable: Log = undefined;
    try undurable.init(none);
    defer undurable.deinit();
    for (0..20) |_| try undurable.commit(payload_len);
    try testing.expectEqual(0, try undurable.zeros(1, undurable.writer.offset));
}

test "writer: zeros end with the segment, and a reader goes on behind them" {
    var log: Log = undefined;
    // Room for 14 frames and 50 bytes.
    try log.init(options(header_size + 1450, 1000));
    defer log.deinit();

    for (0..14) |_| try log.commit(payload_len);
    try testing.expectEqual(50, try log.zeros(1, header_size + 1400));
    for (0..14) |_| try log.commit(payload_len);
    try testing.expectEqual(2, log.writer.current.index);
    for (1..3) |index| {
        try testing.expectEqual(50, try log.zeros(@intCast(index), header_size + 1400));
    }
    try log.expect_all();
    try log.commit(payload_len);
    try testing.expectEqual(3, log.writer.current.index);
    try log.expect_all();
}

/// Writes that would end behind it find the disk full. Global, for `Io` has no place for it.
var disk_end: u64 = 0;

fn write_to_the_end(
    userdata: ?*anyopaque,
    file: Io.File,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
    offset: u64,
) Io.File.WritePositionalError!usize {
    assert(header.len == 0);
    assert(data.len == 1);
    if (offset + data[0].len > disk_end) return error.NoSpaceLeft;
    return testing.io.vtable.fileWritePositional(userdata, file, header, data, splat, offset);
}

test "writer: a disk with room for the frame and not for the zeros takes the frame" {
    var log: Log = undefined;
    // More zeros than one write has.
    try log.init(options(1 << 20, 40_000));
    defer log.deinit();
    for (0..8) |_| try log.commit(payload_len);

    var vtable = testing.io.vtable.*;
    vtable.fileWritePositional = write_to_the_end;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    disk_end = 30_000; // Room for the first part of them.
    const payload = fx.payload_of(log.count, payload_len);
    const lsn = try log.writer.append(io, .record, payload);
    log.writer.check_invariants();
    try testing.expectEqual(header_size + 900, log.writer.offset);
    try testing.expectEqual(0, try log.zeros(1, log.writer.offset)); // It has them back.
    log.lsns[log.count] = lsn;
    log.payloads[log.count] = payload;
    log.count += 1;

    disk_end = log.writer.offset; // Full to the last byte: the log is as it was.
    try testing.expectError(error.NoSpaceLeft, log.writer.append(io, .record, payload));
    try log.expect_all();
    for (0..9) |_| try log.commit(payload_len); // And there is room again.
    try log.expect_all();
}

test "writer: a cancel while the zeros are written leaves the log as it was" {
    var log: Log = undefined;
    try log.init(options(1 << 20, 1000));
    defer log.deinit();
    for (0..8) |_| try log.commit(payload_len);

    var fio: fault_io.FaultIo = undefined;
    fault_io.FaultIo.init(&fio, testing.io, .{
        .write = .canceled,
        .read = .none,
        .after_calls = 0,
    });
    const end = log.writer.offset;
    const payload = fx.payload_of(log.count, payload_len);
    try testing.expectError(error.Canceled, log.writer.append(fio.io(), .record, payload));
    try testing.expectEqual(1, fio.write_calls);
    try fx.expect_position(&log.writer, 1, end, log.lsns[7] + 100);
    try log.commit(payload_len);
    try log.expect_all();
}
