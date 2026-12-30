//! Moving committed pages from the log into the page file (ADR-0006 section 6), so that the log can
//! be cut. The page file always holds the state of one commit, the one the log is needed from.
//!
//! How far: up to the last commit, or to the commit of the oldest reader if that is older. Every
//! reader is at that commit or later, so none looks for an older version of a page than the one
//! that is written, and none reads a page in the page file while it changes: whoever needs that
//! page finds the version in the log until the write is done and synced. Commits that are not
//! durable yet are made so before, for while the page file changes it is a mixture, which only the
//! log can make whole again.
//!
//! Only the one who has the turn to write calls these functions, except `drop_unseen`, which wants
//! the lock of the page's shard held.
//! Allocation: a list of the pages to write, from the store's `gpa`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const frame = @import("../wal/frame.zig");
const errors = @import("errors.zig");
const Key = @import("frames.zig").Key;
const Shard = @import("shard.zig").Shard;
const Store = @import("store.zig").Store;

const Lsn = frame.Lsn;
const Error = errors.Error;
const Item = struct { id: u32, lsn: Lsn, at: Lsn };

/// Forgets the versions of page `id` that no reader sees or will see, under the lock of its shard.
/// While `write_pages` copies some, it counts as a reader of them.
pub fn drop_unseen(store: *Store, io: Io, shard: *Shard, id: u32) void {
    assert(shard == store.shard_of(id));
    const versions = &shard.versions;
    store.mutex.lockUncancelable(io);
    defer store.mutex.unlock(io);

    while (versions.take_unseen(id, &store.snapshots)) |lsn| {
        shard.frames.drop(store.gpa, .{ .id = id, .lsn = lsn });
    }
    const oldest = versions.oldest(id) orelse return;
    assert(oldest.lsn >= 1);
    if (store.snapshots.any_in(0, oldest.lsn)) return; // Somebody sees the page file's version.
    shard.frames.drop(store.gpa, .{ .id = id, .lsn = 0 });
}

/// After a commit: writes back when the log has become long. The commit does not depend on it, so a
/// failure is noted and tried again when the log has grown by as much once more.
pub fn after_commit(store: *Store, io: Io) void {
    const disk = &store.disk.?;
    assert(store.writing);
    if (disk.log_length() < store.write_back_at) return;
    const upto = reach(store, io);
    // With an old reader in the way little would be won for as many syncs.
    if (upto < disk.needed_from + @divFloor(store.options.write_back_bytes, 2)) return;
    if (advance(store, io)) |_| {
        store.stats.write_back_error = null;
        store.write_back_at = store.options.write_back_bytes;
    } else |err| {
        store.stats.write_back_error = err;
        store.write_back_at = disk.log_length() + store.options.write_back_bytes;
    }
}

/// The commit up to which versions may move to the page file.
fn reach(store: *Store, io: Io) Lsn {
    store.mutex.lockUncancelable(io);
    defer store.mutex.unlock(io);

    const oldest = store.snapshots.oldest() orelse return store.committed;
    assert(oldest <= store.committed);
    return oldest;
}

/// Writes back as far as the readers let it and cuts the log.
pub fn advance(store: *Store, io: Io) Error!void {
    const disk = &store.disk.?;
    assert(store.writing);
    assert(!disk.failed);
    if (disk.log == null) return;
    if (reach(store, io) < disk.needed_from) return; // The page file has all of it.
    // From here until the next commit there is nothing to sync, so nobody's sync can fail either.
    try sync_commits(store, io);
    const upto = reach(store, io);
    // Somebody has begun to read meanwhile, at a commit that is no longer in the log.
    if (upto < disk.needed_from) return;
    try write_pages(store, io, upto);
    try disk.advance(io, store.gpa, upto + frame.commit_point_size);
    store.stats.write_backs += 1;
}

/// Every commit is durable, and everybody may see them.
fn sync_commits(store: *Store, io: Io) Error!void {
    const disk = &store.disk.?;
    assert(!disk.failed);
    try disk.sync_log(io);
    store.mutex.lockUncancelable(io);
    defer store.mutex.unlock(io);

    store.snapshots.advance(store.committed);
    assert(store.snapshots.next == store.committed);
}

/// The way out after a failed sync of the log. If commits do not wait for their sync there is none
/// but to open the store again: the disk may not have all that a crash in the middle of `finish`
/// would need.
pub fn repair(store: *Store, io: Io) Error!void {
    assert(store.disk.?.failed);
    assert(store.writing);
    if (!store.options.is_commit_synced) return error.Failed;
    return finish(store, io);
}

/// Writes everything back and makes an end of the log. The way out after a failed sync as well.
/// `Failed` while somebody reads an older commit.
pub fn finish(store: *Store, io: Io) Error!void {
    const disk = &store.disk.?;
    assert(!store.handed);
    if (disk.log == null) return;
    if (!disk.has_failed()) {
        try sync_commits(store, io);
    } else if (store.options.is_commit_synced) {
        drop_lost(store, io);
    } else return error.Failed;
    if (reach(store, io) < store.committed) return error.Failed;
    try write_pages(store, io, store.committed);
    assert(store.versions_count(io) == 0);
    try disk.retire(io, store.gpa);
    store.stats.write_backs += 1;
    store.write_back_at = store.options.write_back_bytes;
    assert(!disk.failed);
}

/// Takes back the commits whose sync has failed. Everybody who made one knows, and nobody else has
/// seen it but a transaction that failed as well.
fn drop_lost(store: *Store, io: Io) void {
    const kept = store.forget_lost(io);
    assert(store.committed == kept);
    for (store.shards) |*shard| {
        shard.lock(io);
        defer shard.unlock(io);

        var it = shard.versions.newest.keyIterator(); // An entry that goes moves no other.
        while (it.next()) |key| {
            const id = key.*;
            assert(id >= 1);
            while (shard.versions.take_lost(id, kept)) |lsn| {
                shard.frames.drop(store.gpa, .{ .id = id, .lsn = lsn });
            }
        }
    }
}

/// Puts the state of commit `upto`, which is durable, into the page file, durable as well, and lets
/// readers use it.
pub fn write_pages(store: *Store, io: Io, upto: Lsn) Error!void {
    const disk = &store.disk.?;
    assert(upto <= store.committed);
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(store.gpa);

    try begin_copying(store, io, upto);
    defer end_copying(store, io, upto);
    try collect(store, io, upto, &items);
    std.mem.sort(Item, items.items, {}, item_less); // The file is written from front to back.
    const count = items.items.len;
    try disk.begin_pages(io, if (count == 0) 1 else items.items[count - 1].id + 1);
    for (items.items) |item| try write_page(store, io, item);
    try disk.sync_pages(io);
    assert(reach(store, io) >= upto); // Nobody begins to read in the past.
    for (items.items) |item| settle(store, io, item);
    store.stats.pages_written_back += count;
}

/// The versions of commit `upto` stay, though its last reader may go meanwhile.
fn begin_copying(store: *Store, io: Io, upto: Lsn) Error!void {
    store.mutex.lockUncancelable(io);
    defer store.mutex.unlock(io);

    assert(store.snapshots.next == store.committed);
    assert(upto <= store.snapshots.next);
    try store.snapshots.begin(store.gpa, upto);
    assert(store.snapshots.oldest().? == upto);
}

fn end_copying(store: *Store, io: Io, upto: Lsn) void {
    store.mutex.lockUncancelable(io);
    defer store.mutex.unlock(io);

    assert(store.snapshots.oldest().? == upto);
    store.snapshots.end(upto);
}

fn item_less(_: void, a: Item, b: Item) bool {
    assert(a.id >= 1);
    assert(b.id >= 1);
    return a.id < b.id;
}

/// The version of each page as of commit `upto`, where that is in the log.
fn collect(store: *Store, io: Io, upto: Lsn, items: *std.ArrayList(Item)) Error!void {
    assert(items.items.len == 0);
    for (store.shards) |*shard| {
        shard.lock(io);
        defer shard.unlock(io);

        try items.ensureUnusedCapacity(store.gpa, shard.versions.newest.count());
        var it = shard.versions.newest.keyIterator();
        while (it.next()) |id| {
            const version = shard.versions.find(id.*, upto) orelse continue;
            assert(version.lsn <= upto);
            items.appendAssumeCapacity(.{ .id = id.*, .lsn = version.lsn, .at = version.at });
        }
    }
}

/// Copies one version into the page file, from the cache or else from the log.
fn write_page(store: *Store, io: Io, item: Item) Error!void {
    const disk = &store.disk.?;
    assert(item.lsn >= 1);
    assert(item.at >= disk.needed_from);
    const shard = store.shard_of(item.id);
    shard.lock(io);
    const cached = shard.frames.find(.{ .id = item.id, .lsn = item.lsn });
    const slot = if (cached) |slot| (if (shard.frames.is_ready(slot)) slot else null) else null;
    if (slot) |held| shard.frames.pin(held);
    const bytes = if (slot) |held| shard.frames.bytes_of(held) else store.scratch;
    shard.unlock(io);
    defer if (slot) |held| {
        store.release(io, .{ .id = item.id, .bytes = bytes, .slot = held });
    };

    if (slot == null) {
        const place = try disk.locate(io, item.id, item.at);
        try disk.read(io, item.id, place, bytes);
    }
    try disk.write_page(io, item.id, bytes);
}

/// The page file has the version `item`: it is what a reader finds who finds no other.
fn settle(store: *Store, io: Io, item: Item) void {
    const shard = store.shard_of(item.id);
    shard.lock(io);
    defer shard.unlock(io);

    drop_unseen(store, io, shard, item.id);
    const oldest = shard.versions.oldest(item.id).?;
    assert(oldest.lsn == item.lsn); // See `begin_copying`.
    assert(oldest.at == item.at);
    shard.versions.take_oldest(item.id);
    const now: Key = .{ .id = item.id, .lsn = 0 };
    assert(shard.frames.find(now) == null); // No reader is before `item`, so it was dropped.
    shard.frames.rename(.{ .id = item.id, .lsn = item.lsn }, now);
}
