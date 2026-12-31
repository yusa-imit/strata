//! A copy of one commit in a page file of its own, while others go on reading and writing: a backup
//! that can be opened (ADR-0006 section 10).
//!
//! The copy is what `Store.close` leaves: every page, no log. Pages on the free list keep their
//! ids, but their content is of no use and may never have been written, so the copy has zeros
//! there. Page 0 names a log, which there is not, from its first byte until all pages are durable:
//! a copy that a crash cut short is `Corrupted` when it is opened and does not pass for a store
//! with nothing in it.
//!
//! The next log of the copy begins at a place of its own, far after the snapshot, so that the logs
//! of the two stores cannot be taken for each other.
//! Allocation: one bit for each page, from the store's `gpa`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const file = @import("../file/file.zig");
const platform = @import("../file/platform.zig");
const header = @import("../page/header.zig");
const freelist = @import("../page/freelist.zig");
const PageManager = @import("../page/manager.zig").PageManager;
const frame = @import("../wal/frame.zig");
const errors = @import("errors.zig");
const meta_page = @import("meta.zig");
const store_mod = @import("store.zig");
const Snapshot = store_mod.Snapshot;
const View = store_mod.View;

const Lsn = frame.Lsn;
const Error = errors.Error;
const Meta = meta_page.Meta;
const map = errors.map;
pub const FreeSet = std.bit_set.DynamicBitSetUnmanaged;

/// How far after the snapshot the next log of a copy begins at least, and at most twice as far: a
/// petabyte, and still a store can be the copy of a copy two thousand times.
const log_start_span: Lsn = 1 << 50;

/// See `Snapshot.copy_to`.
pub fn copy(
    snapshot: *const Snapshot,
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    sync_policy: file.SyncPolicy,
) (Error || error{AlreadyExists})!void {
    assert(name.len >= 1);
    const store = snapshot.store;
    const meta = try snapshot.read_meta(io);
    var is_free = try free_pages(snapshot, io, meta);
    defer is_free.deinit(store.gpa);

    var target: PageManager = undefined;
    PageManager.create_unfinished(&target, io, dir, name, .{
        .page_size = store.page_size,
        .page_count_max = std.math.maxInt(u32),
        .sync_policy = sync_policy,
    }, snapshot.lsn) catch |err| return switch (err) {
        error.AlreadyExists => error.AlreadyExists,
        else => |other| map(other),
    };
    errdefer dir.deleteFile(io, name) catch {}; // Nobody can open what is there.
    defer target.close(io);

    target.ensure_page_count(io, meta.page_count) catch |err| return map(err);
    var buffer: [header.page_size_max]u8 = undefined;
    for (@backingInt(meta_page.id)..meta.page_count) |index| {
        const id: u32 = @intCast(index);
        if (is_free.isSet(id)) continue;
        const view = try snapshot.read(io, id);
        defer snapshot.release(io, view);

        const is_stamped = store.on_disk() != null; // Without a disk there was no need to.
        const image = if (is_stamped) view.bytes else buffer[0..store.page_size];
        if (!is_stamped) stamp(buffer[0..store.page_size], view, snapshot.lsn);
        target.write_image(io, @fromBackingInt(id), image) catch |err| return map(err);
    }
    target.sync_writes(io) catch |err| return map(err);
    target.detach_log(io, try log_start(io, snapshot.lsn)) catch |err| return map(err);
    target.sync(io) catch |err| return map(err);
    if (sync_policy != .none) platform.sync_dir(io, dir) catch |err| return map(err);
    assert(target.page_count == meta.page_count);
}

fn stamp(page: []u8, view: View, lsn: Lsn) void {
    assert(page.len == view.bytes.len);
    assert(view.id >= 1);
    @memcpy(page, view.bytes);
    const page_type = header.peek(page).page_type;
    header.encode(page, @fromBackingInt(view.id), .{ .page_type = page_type, .lsn = lsn });
}

fn log_start(io: Io, lsn: Lsn) error{LsnExhausted}!Lsn {
    assert(lsn < frame.lsn_limit);
    if (frame.lsn_limit - lsn <= 2 * log_start_span) return error.LsnExhausted;
    var random: [8]u8 = undefined;
    io.random(&random);
    const start = lsn + log_start_span + std.mem.readInt(u64, &random, .little) % log_start_span;
    assert(start < frame.lsn_limit);
    return start;
}

/// The pages that the list names. Its trunks are pages as any other and are copied.
pub fn free_pages(snapshot: *const Snapshot, io: Io, meta: Meta) Error!FreeSet {
    const gpa = snapshot.store.gpa;
    assert(meta.free_count < meta.page_count);
    var is_free: FreeSet = try .initEmpty(gpa, meta.page_count);
    errdefer is_free.deinit(gpa);

    var count: u32 = 0;
    var next = meta.free_head;
    while (next) |id| {
        const view = try snapshot.read(io, @backingInt(id));
        defer snapshot.release(io, view);

        const trunk = freelist.decode_trunk(view.bytes, id) catch |err| return map(err);
        count += 1 + trunk.count;
        if (count > meta.free_count) return error.Corrupted; // Also a list that is a ring.
        for (0..trunk.count) |index| {
            const free_id = @backingInt(freelist.trunk_entry(view.bytes, @intCast(index)));
            if (free_id >= meta.page_count or is_free.isSet(free_id)) return error.Corrupted;
            is_free.set(free_id);
        }
        next = trunk.next;
        if (next) |after| if (@backingInt(after) >= meta.page_count) return error.Corrupted;
    }
    if (count != meta.free_count) return error.Corrupted;
    assert(is_free.count() <= count);
    return is_free;
}

test {
    _ = @import("copy_test.zig"); // Contract tests live in their own files.
}
