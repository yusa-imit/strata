//! Contract tests for the `synced` frame (ADR-0003 section 6): type 5, an 8-byte `durable_lsn`
//! with `lsn_first <= durable_lsn < lsn`. The golden bytes were derived outside the codec.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const f = @import("frame.zig");

const Lsn = f.Lsn;

/// A `synced` frame at LSN 41 that says the frame at LSN 24 was durable.
const golden_synced = [_]u8{
    0x08, 0x00, 0x00, 0x00, // len 8
    0x05, 0xce, 0x24, 0x93, // crc 0x9324CE05 (seed u64le 41)
    0x29, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // lsn 41
    0x05, // type synced
    0x18, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // durable_lsn 24
};

fn forge(out: []u8, lsn: Lsn, payload: []const u8) u32 {
    assert(payload.len <= out.len - f.frame_header_size);
    const total: u32 = f.frame_header_size + @as(u32, @intCast(payload.len));
    std.mem.writeInt(u32, out[0..4], @intCast(payload.len), .little);
    std.mem.writeInt(u32, out[4..8], 0, .little);
    std.mem.writeInt(u64, out[8..16], lsn, .little);
    out[16] = @backingInt(f.Type.synced);
    assert(total <= out.len);
    @memcpy(out[f.frame_header_size..][0..payload.len], payload);
    std.mem.writeInt(u32, out[4..8], f.checksum(out[0..total], lsn), .little);
    return total;
}

test "synced frame: golden bytes decode and re-encode byte for byte" {
    try testing.expectEqual(@as(u8, 5), @backingInt(f.Type.synced));
    try testing.expectEqual(@as(u32, golden_synced.len), f.synced_size);
    const got = try f.decode(&golden_synced, 41);
    try testing.expectEqual(f.Type.synced, got.frame_type);
    try testing.expectEqual(@as(Lsn, 24), f.synced_lsn(got.payload));

    var out: [32]u8 = undefined;
    const used = f.encode(&out, 41, .synced, &f.synced_payload(24));
    try testing.expectEqualSlices(u8, &golden_synced, out[0..used]);
}

test "synced frame: durable_lsn must lie in [lsn_first, lsn)" {
    var out: [64]u8 = undefined;
    const lsn: Lsn = 500;
    for ([_]Lsn{ 1, 24, 499 }) |durable| {
        const used = f.encode(&out, lsn, .synced, &f.synced_payload(durable));
        const got = try f.decode(out[0..used], lsn);
        try testing.expectEqual(durable, f.synced_lsn(got.payload));
    }
    for ([_]Lsn{ 0, 500, 501, std.math.maxInt(u64) }) |durable| {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, durable, .little);
        const used = forge(&out, lsn, &raw);
        try testing.expectError(error.Corrupted, f.decode(out[0..used], lsn));
        try testing.expect(f.intact(out[0..used], lsn)); // Never a crash artifact.
    }
}

test "synced frame: any payload length but 8 is Corrupted" {
    var out: [64]u8 = undefined;
    const nine = f.synced_payload(24) ++ [_]u8{0};
    for ([_][]const u8{ &.{}, nine[0..7], &nine }) |bad| {
        const used = forge(&out, 500, bad);
        try testing.expectError(error.Corrupted, f.decode(out[0..used], 500));
        try testing.expect(f.intact(out[0..used], 500));
    }
}
