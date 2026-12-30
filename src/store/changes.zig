//! What a transaction has changed, as bytes, and the same change in another store (ADR-0007
//! section 2). Two stores that began alike and get the same changes in the same order have the same
//! pages under the same ids, whatever made the changes in the first one.
//!
//! Layout, little-endian: `version u32`, `page_size u32`, then the meta page as it is in the end,
//! without the note: `page_count u32`, `free_head u32`, `free_count u32`; `pages_count u32`; and
//! each changed page as a `Delta`, in ascending order of the ids.
//!
//! Changes that are too many for one piece come in parts, and each part is laid out like that, with
//! the meta page as it is after the last one.
//!
//! A page that the last commit does not use may have other bytes in each of the stores: nobody
//! reads them, and a copy (`stream.zig`) leaves them out. So a page that was allocated is told in
//! whole, and only one that the last commit uses by how it differs from there.
//! Allocation: the list of ids and one page, from the store's `gpa`; `out` grows with the `gpa` of
//! the call.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const header = @import("../page/header.zig");
const Delta = @import("delta.zig").Delta;
const delta = @import("delta.zig");
const errors = @import("errors.zig");
const Meta = @import("meta.zig").Meta;
const store_mod = @import("store.zig");
const transaction = @import("transaction.zig");

const Error = errors.Error;
const Page = transaction.Page;
const Transaction = transaction.Transaction;

pub const WriteError = Error || error{ChangesTooLong};

const version: u32 = 1;
const head_words = 6;
const head_size: u32 = head_words * 4;

/// The least that a part can be told to take, so that any page has room in it.
pub fn part_bytes_min(page_size: u32) u32 {
    assert(header.page_size_valid(page_size));
    return head_size + delta.bytes_max(page_size);
}

/// See `Transaction.write_changes`.
pub fn write(
    tx: *Transaction,
    io: Io,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    bytes_max: usize,
) WriteError!bool {
    assert(bytes_max > head_size);
    var parts: Parts = try .init(tx);
    defer parts.deinit();
    const has_changes = try parts.next(io, gpa, out, bytes_max);
    if (!parts.is_over) return error.ChangesTooLong;
    return has_changes;
}

/// See `Transaction.changes_in_parts`.
pub const Parts = struct {
    tx: *Transaction,
    /// The pages that may have changed. The ones from `index` on have not been told yet.
    ids: []const u32,
    index: usize = 0,
    /// Room for a page that is in the log.
    scratch: []u8,
    has_told: bool = false,
    is_over: bool = false,

    pub fn init(tx: *Transaction) Allocator.Error!Parts {
        assert(tx.store.writing);
        const ids = try changed_ids(tx);
        errdefer tx.store.gpa.free(ids);
        const scratch = try tx.store.gpa.alloc(u8, tx.store.page_size);
        assert(ids.len == tx.pages.count());
        return .{ .tx = tx, .ids = ids, .scratch = scratch };
    }

    pub fn deinit(self: *Parts) void {
        assert(self.index <= self.ids.len);
        assert(self.scratch.len == self.tx.store.page_size);
        self.tx.store.gpa.free(self.scratch);
        self.tx.store.gpa.free(self.ids);
        self.* = undefined;
    }

    /// Appends the next part to `out`, `bytes_max` bytes at most. Returns false and appends nothing
    /// if there is none, and `is_over` says so beforehand. With less than `part_bytes_min` bytes,
    /// a page can be `ChangesTooLong`.
    pub fn next(
        self: *Parts,
        io: Io,
        gpa: Allocator,
        out: *std.ArrayList(u8),
        bytes_max: usize,
    ) WriteError!bool {
        assert(bytes_max > head_size);
        assert(self.tx.store.writing);
        if (self.is_over) return false;
        const tx = self.tx;
        const meta = tx.meta;
        const start = out.items.len;
        errdefer out.shrinkRetainingCapacity(start);
        try out.appendNTimes(gpa, 0, head_size);
        var pages_count: u32 = 0;
        // Behind the last page there can be some that are left over from before a savepoint that
        // was rolled back: no page is there now.
        while (self.index < self.ids.len and self.ids[self.index] < meta.page_count) {
            const id = self.ids[self.index];
            const end = out.items.len;
            const has_changed = try write_page(tx, io, gpa, out, id, self.scratch);
            if (out.items.len - start > bytes_max) {
                if (pages_count == 0) return error.ChangesTooLong;
                out.shrinkRetainingCapacity(end); // The first one of the next part.
                break;
            }
            pages_count += @intFromBool(has_changed);
            self.index += 1;
        } else self.is_over = true;

        const is_empty = pages_count == 0 and
            (self.has_told or !try meta_has_changed(tx, io));
        if (is_empty) {
            assert(self.is_over);
            out.shrinkRetainingCapacity(start);
            return false;
        }
        self.has_told = true;
        const words: [head_words]u32 = .{
            version,
            tx.store.page_size,
            meta.page_count,
            meta.head(),
            meta.free_count,
            pages_count,
        };
        for (words, 0..) |word, index| {
            std.mem.writeInt(u32, out.items[start + 4 * index ..][0..4], word, .little);
        }
        assert(out.items.len - start <= bytes_max);
        return true;
    }
};

fn changed_ids(tx: *Transaction) Allocator.Error![]u32 {
    const ids = try tx.store.gpa.alloc(u32, tx.pages.count());
    var it = tx.pages.iterator();
    for (ids) |*id| {
        const entry = it.next().?;
        assert(entry.value_ptr.pins == 0);
        assert(entry.key_ptr.* >= store_mod.page_id_first);
        id.* = entry.key_ptr.*;
    }
    std.mem.sort(u32, ids, {}, std.sort.asc(u32));
    return ids;
}

/// Returns false if the page is as the last commit has it.
fn write_page(
    tx: *Transaction,
    io: Io,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    id: u32,
    scratch: []u8,
) Error!bool {
    const page = tx.pages.getPtr(id).?;
    if (page.bytes.len == 0) try tx.read_image(io, id, page.at, scratch);
    const bytes: []const u8 = if (page.bytes.len == 0) scratch else page.bytes;
    if (page.is_blank) {
        try delta.append(gpa, out, id, null, bytes);
        return true;
    }
    const base = try tx.store.read(io, id, tx.base);
    defer tx.store.release(io, base);
    assert(base.bytes.len == bytes.len);
    assert(base.page_type() == @backingInt(header.peek(bytes).page_type));
    const from = header.header_size;
    if (std.mem.eql(u8, base.bytes[from..], bytes[from..])) return false;
    try delta.append(gpa, out, id, base.bytes, bytes);
    return true;
}

fn meta_has_changed(tx: *Transaction, io: Io) Error!bool {
    assert(tx.store.writing);
    assert(tx.base == tx.store.committed);
    const base: store_mod.Snapshot = .{ .store = tx.store, .lsn = tx.base };
    var before = try base.read_meta(io);
    before.note = tx.meta.note;
    return !std.meta.eql(before, tx.meta);
}

/// See `Transaction.apply_changes`.
pub fn apply(tx: *Transaction, io: Io, bytes: []const u8) Error!void {
    assert(tx.store.writing);
    assert(tx.points.level() == 0);
    if (bytes.len < head_size) return error.Corrupted;
    var words: [head_words]u32 = undefined;
    for (&words, 0..) |*word, index| {
        word.* = std.mem.readInt(u32, bytes[4 * index ..][0..4], .little);
    }
    if (words[0] != version or words[1] != tx.store.page_size) return error.Corrupted;
    const meta: Meta = try .of(words[2], words[3], words[4], tx.meta.note);
    if (meta.page_count < tx.meta.page_count) return error.Corrupted; // It never shrinks.
    if (meta.page_count > tx.store.options.page_count_max) return error.NoSpaceLeft;
    tx.meta = meta;

    var rest = bytes[head_size..];
    var id_before: u32 = store_mod.page_id_first - 1;
    for (0..words[5]) |_| {
        const change = try Delta.take(&rest, tx.store.page_size);
        if (change.id <= id_before) return error.Corrupted;
        try apply_page(tx, io, &change);
        id_before = change.id;
    }
    if (rest.len > 0) return error.Corrupted;
}

/// Makes one change. For `stream.zig` as well.
pub fn apply_page(tx: *Transaction, io: Io, change: *const Delta) Error!void {
    if (change.id < store_mod.page_id_first) return error.Corrupted;
    if (change.id >= tx.meta.page_count) return error.Corrupted;
    const page_type = @backingInt(change.page_type);
    if (page_type < store_mod.page_type_min and change.page_type != .free_trunk) {
        return error.Corrupted;
    }
    const edit = if (change.is_blank) try tx.blank(io, change.id) else try tx.write(io, change.id);
    defer tx.release_edit(edit);

    assert(edit.id == change.id);
    assert(edit.bytes.len == tx.store.page_size);
    try change.apply(edit.bytes);
    // A trunk of the free list is sealed while the transaction is open too: `freelist.zig` leaves
    // it so, and verifies it whenever it looks at one.
    if (change.page_type == .free_trunk) {
        const fields: header.Header = .{ .page_type = .free_trunk, .lsn = 0 };
        header.encode(edit.bytes, @fromBackingInt(change.id), fields);
    }
}

test {
    _ = @import("changes_test.zig"); // Contract tests live in their own files.
}
