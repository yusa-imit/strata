//! One page as the bytes in which it differs from another one (ADR-0007 section 2): from what it
//! was before, or from zeros. Pure: bytes in, bytes out.
//!
//! Layout, little-endian: `id u32`, `page_type u8`, `is_blank u8`, `runs_count u16`, `crc u32` of
//! the page after its header as it is in the end, then the runs: `offset u16` after the page
//! header, `length u16`, and as many bytes. Runs are in ascending order and do not touch.
//!
//! The header of the page is not in it, but for the type: LSN and checksum are of the store that
//! writes the page.
//! Bad bytes are `Corrupted`, and so is a page that does not end up as `crc` says, because it was
//! not what it should have been before.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const crc32c = @import("../codec.zig").crc32c;
const header = @import("../page/header.zig");

const head_size: u32 = 12;
const run_head_size: u32 = 4;
const Word = u64;
const word_size = @sizeOf(Word);

/// The most bytes that one page takes: every other word of it has changed.
pub fn bytes_max(page_size: u32) u32 {
    assert(header.page_size_valid(page_size));
    const words = @divExact(page_size - header.header_size, word_size);
    return head_size + words * word_size + @divFloor(words + 1, 2) * run_head_size;
}

/// Appends what makes `page` out of `base`, or out of zeros if that is null.
pub fn append(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    id: u32,
    base: ?[]const u8,
    page: []const u8,
) Allocator.Error!void {
    assert(id >= 1);
    assert(header.page_size_valid(@intCast(page.len)));
    if (base) |bytes| assert(bytes.len == page.len);
    try out.ensureUnusedCapacity(gpa, bytes_max(@intCast(page.len)));
    const payload = page[header.header_size..];
    const start = out.items.len;
    out.appendSliceAssumeCapacity(&@as([head_size]u8, @splat(0)));
    var runs_count: u16 = 0;
    var at: u32 = 0;
    while (next_run(base, payload, at)) |run| : (at = run.end) {
        const head = out.addManyAsArrayAssumeCapacity(run_head_size);
        std.mem.writeInt(u16, head[0..2], @intCast(run.begin), .little);
        std.mem.writeInt(u16, head[2..4], @intCast(run.end - run.begin), .little);
        out.appendSliceAssumeCapacity(payload[run.begin..run.end]);
        runs_count += 1;
    }
    const head = out.items[start..][0..head_size];
    std.mem.writeInt(u32, head[0..4], id, .little);
    head[4] = @backingInt(header.peek(page).page_type);
    head[5] = @intFromBool(base == null);
    std.mem.writeInt(u16, head[6..8], runs_count, .little);
    std.mem.writeInt(u32, head[8..12], crc32c.checksum(payload), .little);
    assert(out.items.len - start <= bytes_max(@intCast(page.len)));
}

const Run = struct { begin: u32, end: u32 };

/// The next bytes from `from` on that differ, in whole words but for the equal bytes at both ends.
fn next_run(base: ?[]const u8, payload: []const u8, from: u32) ?Run {
    assert(payload.len % word_size == 0);
    var begin = std.mem.alignForward(u32, from, word_size);
    while (begin < payload.len and word_is_same(base, payload, begin)) begin += word_size;
    if (begin >= payload.len) return null;
    var end = begin + word_size;
    while (end < payload.len and !word_is_same(base, payload, end)) end += word_size;
    while (byte_is_same(base, payload, begin)) begin += 1;
    while (byte_is_same(base, payload, end - 1)) end -= 1;
    assert(begin < end);
    return .{ .begin = begin, .end = end };
}

fn word_is_same(base: ?[]const u8, payload: []const u8, at: u32) bool {
    assert(at % word_size == 0);
    assert(at + word_size <= payload.len);
    const word = std.mem.readInt(Word, payload[at..][0..word_size], .little);
    const bytes = base orelse return word == 0;
    return word == std.mem.readInt(Word, bytes[header.header_size + at ..][0..word_size], .little);
}

fn byte_is_same(base: ?[]const u8, payload: []const u8, at: u32) bool {
    assert(at < payload.len);
    assert(payload.len % word_size == 0);
    const bytes = base orelse return payload[at] == 0;
    return payload[at] == bytes[header.header_size + at];
}

pub const Delta = struct {
    id: u32,
    page_type: header.Type,
    /// It builds on zeros, whatever the page was before.
    is_blank: bool,
    crc: u32,
    runs_count: u16,
    runs: []const u8,

    /// Takes the first one off `rest`. What it returns borrows from there.
    pub fn take(rest: *[]const u8, page_size: u32) error{Corrupted}!Delta {
        assert(header.page_size_valid(page_size));
        const bytes = rest.*;
        if (bytes.len < head_size) return error.Corrupted;
        const self: Delta = .{
            .id = std.mem.readInt(u32, bytes[0..4], .little),
            .page_type = @fromBackingInt(bytes[4]),
            .is_blank = bytes[5] == 1,
            .runs_count = std.mem.readInt(u16, bytes[6..8], .little),
            .crc = std.mem.readInt(u32, bytes[8..12], .little),
            .runs = undefined,
        };
        if (self.id == 0 or bytes[4] == 0 or bytes[5] > 1) return error.Corrupted;
        const runs = bytes[head_size..];
        const payload_size = page_size - header.header_size;
        var at: usize = 0;
        var end_before: u32 = 0;
        for (0..self.runs_count) |_| {
            if (runs.len - at < run_head_size) return error.Corrupted;
            const offset = std.mem.readInt(u16, runs[at..][0..2], .little);
            const length = std.mem.readInt(u16, runs[at + 2 ..][0..2], .little);
            at += run_head_size;
            if (offset < end_before or length == 0) return error.Corrupted;
            if (@as(u32, offset) + length > payload_size) return error.Corrupted;
            if (runs.len - at < length) return error.Corrupted;
            at += length;
            end_before = @as(u32, offset) + length;
        }
        rest.* = runs[at..];
        assert(end_before <= payload_size);
        return .{
            .id = self.id,
            .page_type = self.page_type,
            .is_blank = self.is_blank,
            .crc = self.crc,
            .runs_count = self.runs_count,
            .runs = runs[0..at],
        };
    }

    /// Makes the change in `page`, which is what `append` had as `base`, or zeros.
    pub fn apply(self: *const Delta, page: []u8) error{Corrupted}!void {
        assert(self.id >= 1);
        const payload = page[header.header_size..];
        var at: usize = 0;
        for (0..self.runs_count) |_| {
            const offset = std.mem.readInt(u16, self.runs[at..][0..2], .little);
            const length = std.mem.readInt(u16, self.runs[at + 2 ..][0..2], .little);
            at += run_head_size;
            @memcpy(payload[offset..][0..length], self.runs[at..][0..length]);
            at += length;
        }
        assert(at == self.runs.len); // `take` has measured them.
        if (crc32c.checksum(payload) != self.crc) return error.Corrupted;
        header.poke_type(page, self.page_type);
    }
};

const testing = std.testing;

fn page_of(seed: u64, comptime size: u32) [size]u8 {
    comptime assert(header.page_size_valid(size));
    var prng = std.Random.DefaultPrng.init(seed);
    var page: [size]u8 = undefined;
    prng.random().bytes(&page);
    header.poke_type(&page, @fromBackingInt(200));
    return page;
}

test "delta: any change of a page arrives, and one of a few bytes is short" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const base = page_of(1, 512);
    var prng = std.Random.DefaultPrng.init(2);
    const random = prng.random();
    for (0..500) |round| {
        var page = base;
        const changes = random.uintLessThan(usize, 60);
        for (0..changes) |_| {
            const at = random.intRangeLessThan(usize, header.header_size, page.len);
            page[at] = random.int(u8);
        }
        const from: ?[]const u8 = if (round % 3 == 0) null else &base;
        out.clearRetainingCapacity();
        try append(testing.allocator, &out, 7, from, &page);
        if (from != null) try testing.expect(out.items.len <= head_size + changes * 12);

        var rest: []const u8 = out.items;
        const delta = try Delta.take(&rest, 512);
        try testing.expectEqual(0, rest.len);
        try testing.expectEqual(7, delta.id);
        var made: [512]u8 = if (from == null) @splat(0) else base;
        try delta.apply(&made);
        try testing.expectEqualSlices(u8, page[header.header_size..], made[header.header_size..]);
        try testing.expectEqual(200, @backingInt(header.peek(&made).page_type));
    }
}

test "delta: a page that was something else before is noticed" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const base = page_of(3, 512);
    var page = base;
    page[100] +%= 1;
    try append(testing.allocator, &out, 7, &base, &page);
    var rest: []const u8 = out.items;
    const delta = try Delta.take(&rest, 512);
    var other = base;
    other[300] +%= 1;
    try testing.expectError(error.Corrupted, delta.apply(&other));
}

test "delta: no bytes make it read or write where it should not" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const base = page_of(4, 512);
    const page = page_of(5, 512);
    try append(testing.allocator, &out, 7, &base, &page);
    try testing.expect(out.items.len <= bytes_max(512));
    var prng = std.Random.DefaultPrng.init(6);
    const random = prng.random();
    for (0..20_000) |_| {
        const bytes = try testing.allocator.dupe(u8, out.items);
        defer testing.allocator.free(bytes);
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            bytes[random.uintLessThan(usize, @min(bytes.len, 40))] = random.int(u8);
        }
        var rest: []const u8 = bytes[0..random.uintAtMost(usize, bytes.len)];
        const delta = Delta.take(&rest, 512) catch continue;
        var made = base;
        delta.apply(&made) catch continue;
        try testing.expectEqualSlices(u8, page[header.header_size..], made[header.header_size..]);
    }
}
