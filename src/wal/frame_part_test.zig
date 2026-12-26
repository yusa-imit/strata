//! Contract tests for the `part` frame (ADR-0003 section 6): type 6, the type and the length of a
//! record, an offset in it and the bytes from there on, at least one and never all of them. The
//! golden bytes were derived outside the codec.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const f = @import("frame.zig");

/// A `part` frame at LSN 41 with the bytes 3 and 4 of a `record` of 5.
const golden_part = [_]u8{
    0x13, 0x00, 0x00, 0x00, // len 19
    0xc8, 0x1c, 0xb7, 0xb0, // crc 0xB0B71CC8 (seed u64le 41)
    0x29, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // lsn 41
    0x06, // type part
    0x01, // record_type record
    0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // total 5
    0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // offset 3
    'x',  'y',
};

const Fields = struct { record_type: u8, total: u64, offset: u64, data: []const u8 };

/// The payload that says so, whether it may or not.
fn forge(out: []u8, fields: Fields) []const u8 {
    assert(out.len >= f.part_prefix_size + fields.data.len);
    assert(fields.data.len <= 16);
    out[0] = fields.record_type;
    std.mem.writeInt(u64, out[1..9], fields.total, .little);
    std.mem.writeInt(u64, out[9..17], fields.offset, .little);
    @memcpy(out[17..][0..fields.data.len], fields.data);
    return out[0 .. 17 + fields.data.len];
}

test "part frame: golden bytes decode and re-encode byte for byte" {
    try testing.expectEqual(@as(u8, 6), @backingInt(f.Type.part));
    const got = try f.decode(&golden_part, 41);
    try testing.expectEqual(f.Type.part, got.frame_type);
    const part = f.part_of(got.payload);
    try testing.expectEqual(f.Type.record, part.record_type);
    try testing.expectEqual(@as(u64, 5), part.total);
    try testing.expectEqual(@as(u64, 3), part.offset);
    try testing.expectEqualStrings("xy", part.data);

    var out: [64]u8 = undefined;
    const payload = f.part_prefix(.record, 5, 3) ++ "xy";
    const used = f.encode(&out, 41, .part, payload);
    try testing.expectEqualSlices(u8, &golden_part, out[0..used]);
}

test "part frame: only some of the bytes of a consumer's record are valid" {
    var buf: [64]u8 = undefined;
    const good = [_]Fields{
        .{ .record_type = 1, .total = 3, .offset = 0, .data = "ab" },
        .{ .record_type = 1, .total = 3, .offset = 1, .data = "ab" },
        .{ .record_type = 128, .total = 1 << 40, .offset = (1 << 40) - 1, .data = "a" },
        .{ .record_type = 255, .total = (1 << 63) - 1, .offset = 7, .data = "abc" },
    };
    for (good) |fields| {
        const payload = forge(&buf, fields);
        try testing.expect(f.payload_valid(6, 500, payload));
        try testing.expectEqual(fields.offset, f.part_of(payload).offset);
    }
    const max = std.math.maxInt(u64);
    const bad = [_]Fields{
        .{ .record_type = 0, .total = 3, .offset = 0, .data = "ab" }, // Types with rules of
        .{ .record_type = 3, .total = 9, .offset = 0, .data = "ab" }, // their own.
        .{ .record_type = 6, .total = 3, .offset = 0, .data = "ab" },
        .{ .record_type = 127, .total = 3, .offset = 0, .data = "ab" },
        .{ .record_type = 1, .total = 3, .offset = 0, .data = "" }, // Nothing of it.
        .{ .record_type = 1, .total = 2, .offset = 0, .data = "ab" }, // All of it.
        .{ .record_type = 1, .total = 0, .offset = 0, .data = "ab" },
        .{ .record_type = 1, .total = 3, .offset = 2, .data = "ab" }, // More than that.
        .{ .record_type = 1, .total = 3, .offset = max, .data = "ab" },
        .{ .record_type = 1, .total = max, .offset = max - 1, .data = "ab" },
        .{ .record_type = 1, .total = 1 << 63, .offset = 0, .data = "ab" },
    };
    for (bad) |fields| {
        try testing.expect(!f.payload_valid(6, 500, forge(&buf, fields)));
    }
    for (0..18) |len| try testing.expect(!f.payload_valid(6, 500, golden_part[17..][0..len]));
}
