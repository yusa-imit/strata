//! Page 1 of a store (ADR-0006 section 2): how many pages there are and which are free. It is a
//! page like any other, with versions in the log, so a commit changes it together with the pages it
//! allocates and frees, and a reader sees the counts of its own snapshot.
//!
//! Layout after the page header, little-endian: `page_count u32` at 24, `free_head u32` at 28 (0
//! for none), `free_count u32` at 32, the pages on the free list with its trunks; at 36 the note of
//! the caller (ADR-0007 section 1); zeros from 68 on.
//! Invariants: `page_count >= 2`; `free_head < page_count`; `free_head == 0` iff `free_count == 0`.
//! Allocation: none. Bad bytes are `Corrupted`; the checksum is the business of whoever read them.

const std = @import("std");
const assert = std.debug.assert;
const codec = @import("../codec.zig");
const header = @import("../page/header.zig");

/// The page with this content.
pub const id: header.Id = @fromBackingInt(1);
/// Ids that a caller never gets: page 0 and this page.
pub const page_count_min: u32 = 2;

const offset_page_count: u32 = 24;
const offset_free_head: u32 = 28;
const offset_free_count: u32 = 32;
const offset_note: u32 = 36;
const offset_end: u32 = offset_note + note_size;

/// Bytes that a commit takes along for the caller.
pub const note_size: u32 = 32;
pub const Note = [note_size]u8;

comptime {
    assert(offset_page_count == header.header_size);
    assert(offset_end <= header.page_size_min);
}

pub const Meta = struct {
    page_count: u32,
    free_head: ?header.Id,
    free_count: u32,
    note: Note = @splat(0),

    /// What a new store has: this page and the file header.
    pub const initial: Meta = .{ .page_count = page_count_min, .free_head = null, .free_count = 0 };

    /// The numbers as they are written. `Corrupted` if they contradict each other.
    pub fn of(page_count: u32, first: u32, free_count: u32, note: Note) error{Corrupted}!Meta {
        comptime assert(@backingInt(id) < page_count_min);
        if (page_count < page_count_min) return error.Corrupted;
        if (first >= page_count or first == @backingInt(id)) return error.Corrupted;
        if (free_count > page_count - page_count_min) return error.Corrupted;
        if ((first == 0) != (free_count == 0)) return error.Corrupted;
        return .{
            .page_count = page_count,
            .free_head = if (first == 0) null else @fromBackingInt(first),
            .free_count = free_count,
            .note = note,
        };
    }

    /// `free_head` as it is written.
    pub fn head(self: Meta) u32 {
        const first = self.free_head orelse return 0;
        assert(@backingInt(first) >= page_count_min);
        assert(self.free_count >= 1);
        return @backingInt(first);
    }

    /// Writes the payload into `page`; the caller stamps the header.
    pub fn encode(self: Meta, page: []u8) void {
        assert(self.page_count >= page_count_min);
        assert((self.free_head == null) == (self.free_count == 0));
        @memset(page[header.header_size..], 0);
        std.mem.writeInt(u32, page[offset_page_count..][0..4], self.page_count, .little);
        std.mem.writeInt(u32, page[offset_free_head..][0..4], self.head(), .little);
        std.mem.writeInt(u32, page[offset_free_count..][0..4], self.free_count, .little);
        page[offset_note..][0..note_size].* = self.note;
    }

    /// Reads the payload of `page`, whose header was decoded.
    pub fn decode(page: []const u8) error{Corrupted}!Meta {
        assert(page.len >= header.page_size_min);
        assert(page.len <= header.page_size_max);
        if (header.peek(page).page_type != .store_meta) return error.Corrupted;
        assert(offset_end <= page.len);
        if (!is_zeros(page[offset_end..])) return error.Corrupted;
        return .of(
            std.mem.readInt(u32, page[offset_page_count..][0..4], .little),
            std.mem.readInt(u32, page[offset_free_head..][0..4], .little),
            std.mem.readInt(u32, page[offset_free_count..][0..4], .little),
            page[offset_note..][0..note_size].*,
        );
    }
};

/// Each transaction reads page 1 twice, so this must not take a step for each byte. The compiler
/// makes vectors of such a loop in some builds only.
fn is_zeros(bytes: []const u8) bool {
    assert(bytes.len <= header.page_size_max);
    const width = 32;
    var seen: @Vector(width, u8) = @splat(0);
    var start: usize = 0;
    while (start + width <= bytes.len) : (start += width) {
        const part: @Vector(width, u8) = bytes[start..][0..width].*;
        seen |= part;
    }
    assert(bytes.len - start < width);
    var rest = @reduce(.Or, seen);
    for (bytes[start..]) |byte| rest |= byte;
    return rest == 0;
}

test "meta: a byte that is not zero is seen wherever it is" {
    var bytes: [100]u8 = @splat(0);
    for (0..bytes.len + 1) |length| {
        try std.testing.expect(is_zeros(bytes[0..length]));
        for (0..length) |place| {
            bytes[place] = 1;
            defer bytes[place] = 0;
            try std.testing.expect(!is_zeros(bytes[0..length]));
            try std.testing.expect(is_zeros(bytes[0..place]));
        }
    }
}

test "meta: what was written is read, and nothing else" {
    var page: [512]u8 = @splat(0);
    const meta: Meta = .{
        .page_count = 9,
        .free_head = @fromBackingInt(4),
        .free_count = 3,
        .note = @splat('n'),
    };
    meta.encode(&page);
    header.encode(&page, id, .{ .page_type = .store_meta, .lsn = 1 });
    try std.testing.expectEqual(meta, try Meta.decode(&page));
    try std.testing.expectEqual(.store_meta, (try header.decode(&page, id)).page_type);

    page[offset_free_count] = 8; // More than there are pages to be free.
    try std.testing.expectError(error.Corrupted, Meta.decode(&page));
    page[offset_free_count] = 0; // A list without a page.
    try std.testing.expectError(error.Corrupted, Meta.decode(&page));
    page[offset_free_count] = 3;
    page[511] = 1;
    try std.testing.expectError(error.Corrupted, Meta.decode(&page));
}
