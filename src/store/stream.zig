//! One commit as a stream of bytes, and another store that becomes it (ADR-0007 section 3): for one
//! that has missed so many changes that nobody has them any more.
//!
//! Layout, little-endian: `magic`, `version u32`, `page_size u32`, the meta page: `page_count u32`,
//! `free_head u32`, `free_count u32`, the note; then the pages in ascending order of their ids,
//! each as `length u32` and a `Delta` from zeros; and `length` 0. Pages on the free list are left
//! out, because nobody reads them, but not its trunks.
//!
//! Whoever takes the stream does it in one transaction, so readers go on meanwhile, and a crash
//! leaves the old state. The changed pages wait in the log, so that takes room for the store twice
//! more until the next write-back.
//! Allocation: a bit for each page while writing, and one page, from the store's `gpa`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const freelist = @import("../page/freelist.zig");
const changes = @import("changes.zig");
const copy = @import("copy.zig");
const delta = @import("delta.zig");
const errors = @import("errors.zig");
const meta_page = @import("meta.zig");
const store_mod = @import("store.zig");
const Transaction = @import("transaction.zig").Transaction;

const Error = errors.Error;
const Meta = meta_page.Meta;
const Snapshot = store_mod.Snapshot;

pub const WriteError = Error || Io.Writer.Error;
pub const ReadError = Error || error{ReadFailed};

const magic = "stratast";
const version: u32 = 1;
const head_size: u32 = magic.len + 5 * 4 + meta_page.note_size;

/// See `Snapshot.write_to`.
pub fn write(snapshot: *const Snapshot, io: Io, out: *Io.Writer) WriteError!void {
    const store = snapshot.store;
    const gpa = store.gpa;
    const meta = try snapshot.read_meta(io);
    assert(meta.page_count >= meta_page.page_count_min);
    var is_free = try copy.free_pages(snapshot, io, meta);
    defer is_free.deinit(gpa);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);

    try out.writeAll(magic);
    for ([_]u32{
        version, store.page_size, meta.page_count, meta.head(), meta.free_count,
    }) |word| try out.writeInt(u32, word, .little);
    try out.writeAll(&meta.note);
    for (store_mod.page_id_first..meta.page_count) |index| {
        const id: u32 = @intCast(index);
        if (is_free.isSet(id)) continue;
        const view = try snapshot.read(io, id);
        defer snapshot.release(io, view);

        assert(view.bytes.len == store.page_size);
        bytes.clearRetainingCapacity();
        try delta.append(gpa, &bytes, id, null, view.bytes);
        try out.writeInt(u32, @intCast(bytes.items.len), .little);
        try out.writeAll(bytes.items);
    }
    try out.writeInt(u32, 0, .little);
}

/// See `Transaction.replace_all`.
pub fn read(tx: *Transaction, io: Io, source: *Io.Reader) ReadError!void {
    const store = tx.store;
    assert(store.writing);
    assert(tx.points.level() == 0);
    tx.meta = try read_head(tx, source);
    const buffer = try store.gpa.alloc(u8, delta.bytes_max(store.page_size));
    defer store.gpa.free(buffer);

    var id_before: u32 = store_mod.page_id_first - 1;
    var pages_count: u32 = 0;
    var trunks_count: u32 = 0;
    while (true) {
        const length = source.takeInt(u32, .little) catch |err| return map(err);
        if (length == 0) break;
        if (length > buffer.len) return error.Corrupted;
        source.readSliceAll(buffer[0..length]) catch |err| return map(err);
        var rest: []const u8 = buffer[0..length];
        const page = try delta.Delta.take(&rest, store.page_size);
        if (rest.len > 0 or page.id <= id_before or !page.is_blank) return error.Corrupted;
        try changes.apply_page(tx, io, &page);
        id_before = page.id;
        pages_count += 1;
        if (page.page_type == .free_trunk) trunks_count += 1;
    }
    // All are there but the free ones, and the list has those.
    try check_free_list(tx, io, trunks_count);
    const left_out = tx.meta.free_count - trunks_count;
    if (pages_count + left_out != tx.meta.page_count - store_mod.page_id_first) {
        return error.Corrupted;
    }
}

fn check_free_list(tx: *Transaction, io: Io, trunks_count: u32) Error!void {
    var free_count: u32 = 0;
    var next = tx.meta.free_head;
    for (0..trunks_count) |_| {
        const id = next orelse return error.Corrupted;
        const view = try tx.read(io, @backingInt(id));
        defer tx.release(io, view);

        const trunk = freelist.decode_trunk(view.bytes, id) catch |err| return errors.map(err);
        free_count += 1 + trunk.count;
        next = trunk.next;
    }
    if (next != null or free_count != tx.meta.free_count) return error.Corrupted;
    assert(free_count >= trunks_count);
    assert(free_count < tx.meta.page_count);
}

fn read_head(tx: *const Transaction, source: *Io.Reader) ReadError!Meta {
    comptime assert(head_size == 60);
    assert(tx.pages.count() == 0);
    var bytes: [head_size]u8 = undefined;
    source.readSliceAll(&bytes) catch |err| return map(err);
    if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return error.Corrupted;
    var words: [5]u32 = undefined;
    for (&words, 0..) |*word, index| {
        word.* = std.mem.readInt(u32, bytes[magic.len + 4 * index ..][0..4], .little);
    }
    if (words[0] != version or words[1] != tx.store.page_size) return error.Corrupted;
    const note = bytes[head_size - meta_page.note_size ..][0..meta_page.note_size].*;
    const meta: Meta = try .of(words[2], words[3], words[4], note);
    if (meta.page_count > tx.store.options.page_count_max) return error.NoSpaceLeft;
    return meta;
}

/// A stream that ends too early was cut off.
fn map(err: Io.Reader.Error) ReadError {
    assert(@errorName(err).len >= 1);
    assert(err == error.EndOfStream or err == error.ReadFailed);
    return if (err == error.EndOfStream) error.Corrupted else error.ReadFailed;
}

test {
    _ = @import("stream_test.zig"); // Contract tests live in their own files.
}
