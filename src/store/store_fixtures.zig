//! Shared parts of the store tests: options that make everything happen often, and pages whose
//! content says what it should be.
//!
//! Allocation: `std.testing.allocator` through the stores.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const store_mod = @import("store.zig");
pub const Transaction = @import("transaction.zig").Transaction;

pub const Store = store_mod.Store;
pub const Snapshot = store_mod.Snapshot;
pub const Counts = store_mod.Counts;
pub const Lsn = store_mod.Lsn;
pub const Note = store_mod.Note;
pub const page_header_size = store_mod.page_header_size;
pub const page_id_first = store_mod.page_id_first;
pub const Options = store_mod.Options;
pub const name = "test.db";
pub const log_name = "test.db-wal";
pub const page_type: u8 = 130;

/// Small enough that a few commits fill the cache, spill, and write back.
pub const small: Options = .{
    .page_size = 512,
    .page_count_max = 100_000,
    .cache_pages_max = 8,
    .transaction_pages_max = 6,
    .sync_policy = .none,
    .write_back_bytes = 16 * 1024,
    .log_segment_bytes_max = 8 * 1024,
    .log_start_lsn = 1000,
};

/// `small`, but nothing is written back unless a test asks for it.
pub fn patient() Options {
    var options = small;
    options.write_back_bytes = 1 << 40;
    assert(options.page_size == small.page_size);
    assert(options.write_back_bytes > small.write_back_bytes);
    return options;
}

/// Fills the caller's part of a page with bytes that depend on `value`.
pub fn fill(bytes: []u8, value: u64) void {
    const payload = bytes[store_mod.page_header_size..];
    assert(payload.len >= 8);
    assert(payload.len % 8 == 0);
    for (0..payload.len / 8) |index| {
        std.mem.writeInt(u64, payload[index * 8 ..][0..8], value +% index *% 0x9E37, .little);
    }
}

/// The value that `fill` wrote. `MixedUp` if any byte is not from the same `fill`.
pub fn value_of(bytes: []const u8) error{MixedUp}!u64 {
    const payload = bytes[store_mod.page_header_size..];
    assert(payload.len >= 8);
    assert(payload.len % 8 == 0);
    const value = std.mem.readInt(u64, payload[0..8], .little);
    for (0..payload.len / 8) |index| {
        const word = std.mem.readInt(u64, payload[index * 8 ..][0..8], .little);
        if (word != value +% index *% 0x9E37) return error.MixedUp;
    }
    return value;
}

pub fn begin(store: *Store, io: Io, target: *Transaction) !void {
    try store.begin_write(target, io, .none);
    assert(target.state == .open);
    assert(target.store == store);
}

pub fn create(tx: *Transaction, io: Io, value: u64) !u32 {
    const edit = try tx.create(io, page_type);
    defer tx.release_edit(edit);

    assert(std.mem.allEqual(u8, edit.bytes[store_mod.page_header_size..], 0));
    fill(edit.bytes, value);
    assert(edit.id >= store_mod.page_id_first);
    return edit.id;
}

pub fn put(tx: *Transaction, io: Io, id: u32, value: u64) !void {
    const edit = try tx.write(io, id);
    defer tx.release_edit(edit);

    assert(edit.id == id);
    assert(edit.bytes.len == tx.store.page_size);
    fill(edit.bytes, value);
}

pub fn get(tx: *Transaction, io: Io, id: u32) !u64 {
    const view = try tx.read(io, id);
    defer tx.release(io, view);

    assert(view.bytes.len == tx.store.page_size);
    assert(view.id == id);
    return value_of(view.bytes);
}

pub fn see(snapshot: *const Snapshot, io: Io, id: u32) !u64 {
    const view = try snapshot.read(io, id);
    defer snapshot.release(io, view);

    assert(view.bytes.len == snapshot.store.page_size);
    assert(view.id == id);
    return value_of(view.bytes);
}

/// The first number on page `id`, whoever has written it.
pub fn peek(snapshot: *const Snapshot, io: Io, id: u32) !u64 {
    const view = try snapshot.read(io, id);
    defer snapshot.release(io, view);

    assert(view.bytes.len == snapshot.store.page_size);
    assert(view.id == id);
    return std.mem.readInt(u64, view.bytes[store_mod.page_header_size..][0..8], .little);
}

/// What the last commit has on page `id`.
pub fn last(store: *Store, io: Io, id: u32) !u64 {
    var snapshot = try store.begin_read(io);
    defer snapshot.end(io);

    assert(id >= 1);
    assert(snapshot.lsn >= 1); // Others may have committed since.
    return see(&snapshot, io, id);
}

/// True when the store has no log directory.
pub fn is_one_file(io: Io, dir: Io.Dir) bool {
    comptime assert(std.mem.startsWith(u8, log_name, name));
    dir.access(io, log_name, .{}) catch |err| {
        assert(err == error.FileNotFound);
        return true;
    };
    return false;
}
