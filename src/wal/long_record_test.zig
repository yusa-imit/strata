//! Contract tests for `long_record.zig`: what `append` splits, `Joiner` returns as it was, among
//! plain records and across segments; a record without its end is dropped, also when the same
//! one is written again behind it; a part that does not continue the one before is `Corrupted`.
//! What a power cut leaves of long records is in `testing/log_power_test.zig`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const fault_io = @import("../testing/fault_io.zig");
const frame = @import("frame.zig");
const long_record = @import("long_record.zig");
const fx = @import("writer_fixtures.zig");
const rfx = @import("reader_fixtures.zig");

const Joiner = long_record.Joiner;
const Writer = fx.Writer;

const gpa = testing.allocator;
const segments_max: u32 = 64;
const consumer: frame.Type = @fromBackingInt(200);

fn append_ok(w: *Writer, slices: []const []const u8, part_bytes_max: u32) !long_record.Span {
    const before = w.next_lsn;
    assert(part_bytes_max >= 1);
    assert(part_bytes_max <= frame.part_bytes_max);
    const span = try long_record.append(w, testing.io, .record, slices, part_bytes_max);
    w.check_invariants();
    try testing.expectEqual(before, span.first_lsn);
    try testing.expectEqual(w.last_lsn, span.last_lsn);
    return span;
}

/// The records of the log in `dir`, as `Joiner` returns them, are `want`.
fn expect_records(dir: std.Io.Dir, want: []const []const u8) !void {
    assert(want.len <= 512);
    var rd: rfx.Reader = undefined;
    try rfx.open_ok(&rd, dir, segments_max);
    defer rd.deinit(testing.io, gpa);

    var joiner: Joiner = .init(gpa, 1 << 24);
    defer joiner.deinit();

    var count: usize = 0;
    while (try rd.next(testing.io)) |f| {
        const record = try joiner.take(f) orelse continue;
        try testing.expect(count < want.len);
        try testing.expectEqualSlices(u8, want[count], record.payload);
        assert(record.first_lsn <= f.lsn);
        count += 1;
    }
    try testing.expectEqual(want.len, count);
}

/// A `part` frame with `data`, in `buf`.
fn part_frame(buf: []u8, lsn: frame.Lsn, total: u64, offset: u64, data: []const u8) frame.Frame {
    assert(lsn >= frame.lsn_first);
    assert(buf.len >= frame.part_prefix_size + data.len);
    buf[0..frame.part_prefix_size].* = frame.part_prefix(.record, total, offset);
    @memcpy(buf[frame.part_prefix_size..][0..data.len], data);
    const payload = buf[0 .. frame.part_prefix_size + data.len];
    return .{ .lsn = lsn, .frame_type = .part, .payload = payload };
}

test "long record: one that fits is a plain frame, one byte more makes two parts" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = undefined;
    try fx.open_ok(&w, tmp.dir, fx.opts(segments_max, 1 << 20));
    {
        defer w.deinit(testing.io, gpa);
        const plain = try append_ok(&w, &.{ "abc", "", "de" }, 5);
        try testing.expectEqual(plain.first_lsn, plain.last_lsn);
        const empty = try append_ok(&w, &.{}, 5);
        try testing.expectEqual(empty.first_lsn, empty.last_lsn);
        const split = try append_ok(&w, &.{ "abc", "", "def" }, 5);
        const first_size = frame.frame_header_size + frame.part_prefix_size + 5;
        try testing.expectEqual(split.first_lsn + first_size, split.last_lsn);
        const refused = long_record.append(&w, testing.io, .checkpoint, &.{"abcdefgh"}, 5);
        try testing.expectError(error.InvalidFrame, refused);
    }
    try expect_records(tmp.dir, &.{ "abcde", "", "abcdef" });
}

test "long record: random records come back whole, across slices and segments" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x10a6);
    const random = prng.random();
    var records: [120][]const u8 = undefined;
    var w: Writer = undefined;
    try fx.open_ok(&w, tmp.dir, fx.opts(segments_max, 4096));
    {
        defer w.deinit(testing.io, gpa);
        for (&records) |*record| {
            const bytes = try arena.allocator().alloc(u8, random.uintAtMost(u32, 1500));
            random.bytes(bytes);
            record.* = bytes;
            var slices: [40][]const u8 = undefined; // More than one frame is gathered from.
            const count = random.intRangeAtMost(usize, 1, slices.len);
            var rest: []const u8 = bytes;
            for (slices[0 .. count - 1]) |*slice| {
                const len = random.uintAtMost(usize, @min(rest.len, 90));
                slice.* = rest[0..len];
                rest = rest[len..];
            }
            slices[count - 1] = rest;
            _ = try append_ok(&w, slices[0..count], random.intRangeAtMost(u32, 1, 700));
        }
        try testing.expect(w.live_count > 10);
    }
    try expect_records(tmp.dir, &records);
}

test "long record: one of 3 MiB goes through frames of full size" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const bytes = try gpa.alloc(u8, 3 << 20);
    defer gpa.free(bytes);
    var prng: std.Random.DefaultPrng = .init(3);
    prng.random().bytes(bytes);
    var w: Writer = undefined;
    try fx.open_ok(&w, tmp.dir, fx.opts(segments_max, 2 << 20));
    {
        defer w.deinit(testing.io, gpa);
        const span = try append_ok(&w, &.{ bytes[0..7], bytes[7..] }, frame.part_bytes_max);
        try testing.expectEqual(@as(u64, 1 + 3 * @as(u64, frame.frame_bytes_max)), span.last_lsn);
    }
    try expect_records(tmp.dir, &.{bytes});
}

test "long record: one that a full disk has cut short is dropped, and can be written again" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var fio: fault_io.FaultIo = undefined;
    fault_io.FaultIo.init(&fio, testing.io, .{ .write = .zero, .read = .none, .after_calls = 0 });
    var w: Writer = undefined;
    try fx.open_ok(&w, tmp.dir, fx.opts(segments_max, 1 << 20));
    {
        defer w.deinit(testing.io, gpa);
        const long: []const []const u8 = &.{"0123456789"};
        fio.plan.after_calls = 2; // Two of its four parts.
        const failed = long_record.append(&w, fio.io(), .record, long, 3);
        try testing.expectError(error.NoSpaceLeft, failed);
        _ = try append_ok(&w, long, 3);
        fio.plan.after_calls = fio.write_calls + 1;
        const again = long_record.append(&w, fio.io(), .record, long, 3);
        try testing.expectError(error.NoSpaceLeft, again);
        _ = try append_ok(&w, &.{"other"}, 8);
        fio.plan.after_calls = fio.write_calls + 3;
        const last = long_record.append(&w, fio.io(), .record, long, 3);
        try testing.expectError(error.NoSpaceLeft, last); // Nothing behind it.
    }
    try expect_records(tmp.dir, &.{ "0123456789", "other" });
}

test "joiner: a note of the writer may stand between two parts, any other frame ends them" {
    var joiner: Joiner = .init(gpa, 100);
    defer joiner.deinit();

    var bufs: [2][64]u8 = undefined;
    const first = part_frame(&bufs[0], 50, 5, 0, "abc");
    const second = part_frame(&bufs[1], 150, 5, 3, "de");
    const note = frame.synced_payload(50);
    const synced: frame.Frame = .{ .lsn = 100, .frame_type = .synced, .payload = &note };
    try testing.expectEqual(null, try joiner.take(first));
    try testing.expectEqual(null, try joiner.take(synced));
    const whole = (try joiner.take(second)).?;
    try testing.expectEqualStrings("abcde", whole.payload);
    try testing.expectEqual(@as(frame.Lsn, 50), whole.first_lsn);

    const start = frame.checkpoint_payload(50);
    const others = [_]frame.Frame{
        .{ .lsn = 100, .frame_type = .checkpoint, .payload = &start },
        .{ .lsn = 100, .frame_type = .record, .payload = "plain" },
        .{ .lsn = 100, .frame_type = consumer, .payload = "" },
    };
    for (others) |other| {
        try testing.expectEqual(null, try joiner.take(first));
        const got = try joiner.take(other);
        try testing.expectEqual(other.frame_type != .checkpoint, got != null);
        if (got) |record| try testing.expectEqual(other.frame_type, record.frame_type);
        try testing.expectError(error.Corrupted, joiner.take(second));
    }
}

test "joiner: a part that does not continue the one before is Corrupted" {
    var bufs: [2][64]u8 = undefined;
    const first = part_frame(&bufs[0], 50, 6, 0, "abc");
    const wrong = [_]struct { total: u64, offset: u64, record_type: frame.Type }{
        .{ .total = 6, .offset = 2, .record_type = .record }, // Some of it again.
        .{ .total = 6, .offset = 4, .record_type = .record }, // One is missing.
        .{ .total = 7, .offset = 3, .record_type = .record }, // Of a longer record,
        .{ .total = 6, .offset = 3, .record_type = consumer }, // of another type.
    };
    for (wrong) |case| {
        var joiner: Joiner = .init(gpa, 100);
        defer joiner.deinit();

        try testing.expectEqual(null, try joiner.take(first));
        const prefix = frame.part_prefix(case.record_type, case.total, case.offset);
        const payload = prefix ++ "d";
        const next: frame.Frame = .{ .lsn = 100, .frame_type = .part, .payload = payload };
        try testing.expectError(error.Corrupted, joiner.take(next));
    }
    var empty: Joiner = .init(gpa, 100);
    defer empty.deinit();

    const lost = part_frame(&bufs[1], 100, 6, 3, "def");
    try testing.expectError(error.Corrupted, empty.take(lost)); // The first is missing.
}

test "joiner: a record over the limit is refused before memory is taken for it" {
    var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    var joiner: Joiner = .init(failing.allocator(), 10);
    defer joiner.deinit();

    var buf: [64]u8 = undefined;
    const long = part_frame(&buf, 50, 11, 0, "abc");
    try testing.expectError(error.RecordTooLong, joiner.take(long));
    try testing.expect(!failing.has_induced_failure);
    const fits = part_frame(&buf, 50, 10, 0, "abc");
    try testing.expectError(error.OutOfMemory, joiner.take(fits));
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectEqual(null, try joiner.take(fits)); // It may be tried again.
    const rest = part_frame(&buf, 90, 10, 3, "defghij");
    const whole = (try joiner.take(rest)).?;
    try testing.expectEqualStrings("abcdefghij", whole.payload);
}
