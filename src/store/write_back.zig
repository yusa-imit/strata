//! Moving committed pages from the log into the page file (ADR-0006 section 6), so that the log can
//! be cut. The page file always holds the state of one commit, the one the log is needed from.
//!
//! How far: up to the last commit that everybody may see, or to the commit of the oldest reader if
//! that is older. Every reader is at that commit or later, so none looks for an older version of a
//! page than the one that is written, and none reads a page in the page file while it changes:
//! whoever needs that page finds the version in the log until the write is done and synced. The
//! commit is made durable before, if it is not, for while the page file changes it is a mixture,
//! which only the log can make whole again.
//!
//! Beside a writer: a transaction appends to the log and adds versions that are newer, and neither
//! is any business of a write-back. So whoever finds that the log has become long moves the pages
//! after its commit is through and the turn is given away, and only that one waits for it. One at a
//! time: `Store.moving` is held by whoever changes the page file or page 0. Those who need all of
//! it moved, or a new log, hold it as well as the turn, and take the turn first.
//!
//! `drop_unseen` wants the lock of the page's shard held.
//! Allocation: a list of the pages to write, and one page, from the store's `gpa`.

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

/// After a commit, with the turn: notes whether the log has become long. True if whoever has made
/// the commit has to call `if_long` afterwards.
pub fn note_length(store: *Store) bool {
    assert(store.writing);
    assert(!store.handed);
    return note_long(store);
}

/// As `note_length`, for whoever has put a commit into the log that was held, and has not said yet
/// that it counts.
pub fn note_long(store: *Store) bool {
    const disk = store.on_disk() orelse return false;
    assert(store.options.write_back_bytes >= 1);
    if (disk.log_length() < @atomicLoad(u64, &store.write_back_at, .monotonic)) return false;
    @atomicStore(bool, &store.is_log_long, true, .release);
    return store.options.write_back_by == .committer;
}

/// Writes back if the log is long, without the turn, and unless somebody does already. No commit
/// depends on it, so a failure is noted and tried again when the log has grown by as much again.
pub fn if_long(store: *Store, io: Io) void {
    const disk = &store.disk.?;
    assert(store.options.write_back_bytes >= 1);
    if (!store.moving.tryLock()) return;
    defer store.moving.unlock(io);

    @atomicStore(bool, &store.is_log_long, false, .release);
    const length = disk.log_length();
    if (disk.log == null or length < store.write_back_at) return; // Somebody was faster.
    // With an old reader in the way little would be won for as many syncs.
    if (reach(store, io) < disk.needed_from + @divFloor(store.options.write_back_bytes, 2)) return;
    const next = if (move(store, io)) |_| next: {
        store.stats.write_back_error = null;
        break :next store.options.write_back_bytes;
    } else |err| next: {
        store.stats.write_back_error = err;
        break :next disk.log_length() + store.options.write_back_bytes;
    };
    assert(next >= store.options.write_back_bytes);
    @atomicStore(u64, &store.write_back_at, next, .monotonic);
}

/// The commit up to which versions may move to the page file. It never goes back.
fn reach(store: *Store, io: Io) Lsn {
    assert(store.shards.len >= 1);
    store.mutex.lockUncancelable(io);
    defer store.mutex.unlock(io);

    return reach_locked(store);
}

fn reach_locked(store: *const Store) Lsn {
    const next = store.snapshots.next;
    assert(next <= store.committed);
    const oldest = store.snapshots.oldest() orelse return next;
    assert(oldest <= store.committed);
    return @min(oldest, next); // A reader may be at a commit that not everybody sees yet.
}

/// For the one who has the turn: writes back as far as the readers let it and cuts the log, also
/// where it has only just begun.
pub fn advance(store: *Store, io: Io) Error!void {
    const disk = &store.disk.?;
    assert(store.writing);
    assert(!disk.failed);
    assert(store.proposals == .none);
    store.moving.lockUncancelable(io);
    defer store.moving.unlock(io);

    if (disk.log == null) return;
    try sync_commits(store, io);
    if (reach(store, io) < disk.needed_from) return; // The page file has all of it.
    try disk.cut_log(io, store.gpa);
    try move(store, io);
    @atomicStore(bool, &store.is_log_long, false, .release);
}

/// Writes back as far as the readers let it, for whoever holds `Store.moving`. The log begins after
/// that, and the segments that are not needed any more go.
fn move(store: *Store, io: Io) Error!void {
    const disk = &store.disk.?;
    const upto = try begin_moving(store, io);
    {
        defer end_moving(store, io, upto);
        if (upto < disk.needed_from) return; // The page file has all of it.
        assert(upto >= frame.lsn_first);
        assert(disk.log_length() >= frame.commit_point_size);
        try disk.sync_commits(io, upto);
        try write_pages(store, io, upto);
    }
    try disk.advance(io, upto + frame.commit_point_size);
    store.stats.count(.write_backs, 1);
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
    try finish(store, io);
    store.stats.repairs += 1;
}

/// Writes everything back and makes an end of the log. The way out after a failed sync as well.
/// `Failed` while somebody reads an older commit.
pub fn finish(store: *Store, io: Io) Error!void {
    const disk = &store.disk.?;
    assert(!store.handed);
    assert(store.proposals == .none);
    store.moving.lockUncancelable(io);
    defer store.moving.unlock(io);

    if (disk.log == null) return;
    if (!disk.has_failed()) {
        try sync_commits(store, io);
    } else if (store.options.is_commit_synced) {
        drop_lost(store, io);
    } else return error.Failed;
    try write_all(store, io);
    try disk.retire(io, store.gpa);
    store.stats.count(.write_backs, 1);
    @atomicStore(u64, &store.write_back_at, store.options.write_back_bytes, .monotonic);
    @atomicStore(bool, &store.is_log_long, false, .release);
    assert(!disk.failed);
}

/// The page file gets every version, while nobody else reads, writes or moves anything. `Failed` if
/// somebody reads an older commit.
pub fn write_all(store: *Store, io: Io) Error!void {
    const upto = try begin_moving(store, io);
    defer end_moving(store, io, upto);

    if (upto < store.committed) return error.Failed;
    assert(upto == store.committed);
    try write_pages(store, io, upto);
    assert(store.versions_count(io) == 0);
}

/// Takes back the commits whose sync has failed, or that do not count. Everybody who made one
/// knows, and nobody else has seen it but a transaction that failed as well.
pub fn drop_lost(store: *Store, io: Io) void {
    const kept = store.forget_lost(io);
    assert(store.committed == kept);
    if (store.on_disk()) |disk| disk.drop_held(io, store.gpa, kept + 1);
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
/// readers use it. Between `begin_moving` and `end_moving`.
fn write_pages(store: *Store, io: Io, upto: Lsn) Error!void {
    const disk = &store.disk.?;
    assert(upto < frame.lsn_limit);
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(store.gpa);
    const scratch = try store.gpa.alloc(u8, store.page_size);
    defer store.gpa.free(scratch);

    try collect(store, io, upto, &items);
    std.mem.sort(Item, items.items, {}, item_less); // The file is written from front to back.
    const count = items.items.len;
    try disk.begin_pages(io, if (count == 0) 1 else items.items[count - 1].id + 1);
    for (items.items) |item| try write_page(store, io, item, scratch);
    try disk.sync_pages(io);
    assert(reach(store, io) == upto); // Nobody begins to read in the past.
    for (items.items) |item| settle(store, io, item);
    store.stats.count(.pages_written_back, count);
}

/// Reads the commit that is to be moved, in one step with finding it: its versions stay, though
/// its last reader may go meanwhile, and nobody begins to read an older one.
fn begin_moving(store: *Store, io: Io) Error!Lsn {
    store.mutex.lockUncancelable(io);
    defer store.mutex.unlock(io);

    const upto = reach_locked(store);
    assert(upto <= store.snapshots.next);
    try store.snapshots.begin(store.gpa, upto);
    assert(store.snapshots.oldest().? == upto);
    return upto;
}

fn end_moving(store: *Store, io: Io, upto: Lsn) void {
    store.mutex.lockUncancelable(io);
    defer store.mutex.unlock(io);

    assert(store.snapshots.oldest().? == upto);
    assert(upto <= store.snapshots.next);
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
fn write_page(store: *Store, io: Io, item: Item, scratch: []u8) Error!void {
    const disk = &store.disk.?;
    assert(item.lsn >= 1);
    assert(item.at >= disk.needed_from);
    const shard = store.shard_of(item.id);
    shard.lock(io);
    const cached = shard.frames.find(.{ .id = item.id, .lsn = item.lsn });
    const slot = if (cached) |slot| (if (shard.frames.is_ready(slot)) slot else null) else null;
    if (slot) |held| shard.frames.pin(held);
    const bytes = if (slot) |held| shard.frames.bytes_of(held) else scratch;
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
    assert(oldest.lsn == item.lsn); // See `begin_moving`.
    assert(oldest.at == item.at);
    shard.versions.take_oldest(item.id);
    const now: Key = .{ .id = item.id, .lsn = 0 };
    assert(shard.frames.find(now) == null); // No reader is before `item`, so it was dropped.
    shard.frames.rename(.{ .id = item.id, .lsn = item.lsn }, now);
}
