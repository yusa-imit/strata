//! strata.store.Store: pages that change in transactions (ADR-0006). Any number of readers, each
//! seeing one commit from beginning to end, and one writer at a time; neither waits for the other.
//!
//! A commit writes new versions of the pages it changed into the log and leaves the old ones alone,
//! so a reader goes on with the versions of its own commit, and to roll back is to forget. What is
//! in the log moves into the page file now and then (`write_back.zig`), as far as no reader needs
//! older versions of those pages.
//!
//! The parts: `transaction.zig` is the writer, `savepoint.zig` its way back to a point in between;
//! `disk.zig` has the page file, the log and the order of syncs; `shard.zig` with `versions.zig`
//! and `frames.zig`, and `snapshots.zig`, are what is in memory; `open.zig` creates, opens and
//! recovers; `copy.zig` makes backups; `changes.zig` with `delta.zig`, and `stream.zig`, make
//! another store the same (ADR-0007). A store in memory has no disk; all else is the same.
//!
//! Whoever commits gives the turn to the next writer before the disk has the commit, and then waits
//! for it, so one sync does for all who commit at about the same time. The next writer goes on from
//! there, but readers see a commit only once it is durable. A commit that is proposed waits in the
//! same way for the word of the caller, `settle` or `take_back` (ADR-0007 section 5).
//!
//! Thread-safety: every public call here may come from any thread. `mutex` guards `snapshots`,
//! `committed`, `proposals`, `finishing` and the turn, each shard has a lock for its pages, and no
//! call holds one of them while it reads or writes a file. For `moving` nobody waits but those who
//! would do the same. `committed` changes only by the one who has the turn, who may therefore read
//! it without the mutex. A `Snapshot` or `Transaction` belongs to one thread at a time.
//! Cancelation: a request waits until a commit, a write-back, an open or a close is over; stopped
//! half-way, each would look like a disk that has failed (ADR-0006 section 8).
//! Allocation: page buffers and tables from `gpa`, which must be thread-safe.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const file = @import("../file/file.zig");
const header = @import("../page/header.zig");
const frame = @import("../wal/frame.zig");
const segment = @import("../wal/segment.zig");
const changes = @import("changes.zig");
const copy = @import("copy.zig");
const disk_mod = @import("disk.zig");
const errors = @import("errors.zig");
const meta_page = @import("meta.zig");
const open_mod = @import("open.zig");
const Shard = @import("shard.zig").Shard;
const Snapshots = @import("snapshots.zig").Snapshots;
const stream = @import("stream.zig");
const Transaction = @import("transaction.zig").Transaction;
const write_back = @import("write_back.zig");

pub const Lsn = frame.Lsn;
pub const Error = errors.Error;

/// Bytes at the start of every page that belong to strata; a caller must leave them alone.
pub const page_header_size: u32 = header.header_size;
/// The first id a caller gets.
pub const page_id_first: u32 = meta_page.page_count_min;
/// Types that a caller may give its pages.
pub const page_type_min: u8 = 128;
/// Bytes that a commit takes along for the caller, `Transaction.note_set`.
pub const Note = meta_page.Note;

pub const Options = struct {
    /// Of a new store; one that is there keeps its own, which `Store.page_size` tells.
    page_size: u32,
    /// Growth limit, at least 3.
    page_count_max: u32,
    /// Pages kept in memory for reading, more or less, for each shard has its share of them. More
    /// while more are in use at a time.
    cache_pages_max: u32,
    /// Changed pages that a transaction keeps in memory; beyond, they wait in the log.
    transaction_pages_max: u32,
    sync_policy: file.SyncPolicy,
    /// A commit that finds the log this long writes it back into the page file, once it is through
    /// and beside others that read and write.
    write_back_bytes: u64,
    /// Who writes it back: whoever has made that commit, or somebody who calls
    /// `Store.write_back_log` once `Store.is_write_back_due`, for a program in which others wait
    /// for whoever commits.
    write_back_by: enum { committer, caller } = .committer,
    /// Size of the pieces the log is in.
    log_segment_bytes_max: u64,
    /// Whether a commit waits until it is on the disk. Without, it is there once `Store.sync` has
    /// returned, and a power cut before that leaves the store as some commit since the last sync
    /// made it (ADR-0007 section 4). For a caller that has the changes in a log of its own.
    is_commit_synced: bool = true,
    /// Create the page file if it is not there.
    create: bool = true,
    /// Where the log of a new store begins; 0 for a random place, which tells the logs of two
    /// stores apart. For tests that must run the same way twice.
    log_start_lsn: Lsn = 0,

    pub fn check(self: Options) void {
        assert(header.page_size_valid(self.page_size));
        assert(self.page_count_max > meta_page.page_count_min);
        assert(self.cache_pages_max >= 1);
        assert(self.transaction_pages_max >= 1);
        assert(self.write_back_bytes >= 1);
        assert(self.log_segment_bytes_max > segment.segment_header_size);
        assert(self.log_segment_bytes_max <= segment.segment_bytes_limit - frame.frame_bytes_max);
        assert(self.log_start_lsn < frame.lsn_limit / 2);
    }
};

/// What happened since `open`, for tests and for whoever watches a database.
pub const Stats = struct {
    commits: u64 = 0,
    /// Pages that a transaction put into the log before its commit, for lack of room.
    pages_spilled: u64 = 0,
    write_backs: u64 = 0,
    /// Those of them that made an end of a log whose sync had failed.
    repairs: u64 = 0,
    pages_written_back: u64 = 0,
    /// Why the last write-back after a commit failed; null once one has worked again. The commit is
    /// as durable as any, the log just stays longer.
    write_back_error: ?Error = null,

    /// For what `Store.watch` reads meanwhile.
    pub fn count(
        self: *Stats,
        comptime field: enum { commits, write_backs, pages_written_back },
        more: u64,
    ) void {
        const counter = &@field(self, @tagName(field));
        const before = @atomicRmw(u64, counter, .Add, more, .monotonic);
        assert(before +% more >= before);
    }
};

/// See `Store.watch`.
pub const Watched = struct {
    commits: u64,
    write_backs: u64,
    pages_written_back: u64,
    /// Pages that a reader has found in the cache.
    cache_hits: u64 = 0,
    /// And those that had to come from the log or the page file.
    cache_misses: u64 = 0,
};

/// Shards of a store, unless its cache is smaller than that.
pub const shards_max: u32 = 16;

/// No slot of the cache: the bytes are the transaction's own.
pub const slot_none: u32 = std.math.maxInt(u32);

/// A page held for reading. Its bytes stay as they are until it is released.
pub const View = struct {
    id: u32,
    /// The whole page; the caller's part begins at `page_header_size`.
    bytes: []const u8,
    slot: u32,

    /// The type the page was created with.
    pub fn page_type(self: View) u8 {
        assert(self.id >= 1);
        assert(self.bytes.len >= header.page_size_min);
        return @backingInt(header.peek(self.bytes).page_type);
    }
};

/// Pages of a store, the two of strata included, and how many of them are free to be used again.
pub const Counts = struct { pages: u32, free: u32 };

/// One commit, seen for as long as the reader likes.
pub const Snapshot = struct {
    store: *Store,
    lsn: Lsn,

    /// Page `id` as it was at this commit, to be released. `Corrupted` for an id that no page of
    /// this commit has; a caller only gets there by following a damaged link.
    pub fn read(self: *const Snapshot, io: Io, id: u32) Error!View {
        assert(self.lsn < frame.lsn_limit);
        return self.store.read(io, id, self.lsn);
    }

    pub fn release(self: *const Snapshot, io: Io, view: View) void {
        assert(view.slot != slot_none);
        assert(view.bytes.len == self.store.page_size);
        self.store.release(io, view);
    }

    /// What the store counts, as of this commit.
    pub fn counts(self: *const Snapshot, io: Io) Error!Counts {
        const meta = try self.read_meta(io);
        assert(meta.free_count < meta.page_count);
        assert((meta.free_head == null) == (meta.free_count == 0));
        return .{ .pages = meta.page_count, .free = meta.free_count };
    }

    /// The meta page of this commit. For `copy.zig` and `counts`.
    pub fn read_meta(self: *const Snapshot, io: Io) Error!meta_page.Meta {
        const view = try self.read(io, @backingInt(meta_page.id));
        defer self.release(io, view);

        const meta = try meta_page.Meta.decode(view.bytes);
        assert(meta.page_count >= meta_page.page_count_min);
        assert(meta.free_count <= meta.page_count - meta_page.page_count_min);
        return meta;
    }

    /// Writes this commit to the new file `name` in `dir`, a store of its own in one file, while
    /// others read and write. `AlreadyExists` when there is a file by that name with something in
    /// it. After an error nothing new is there; after a crash there may be a file that `open`
    /// refuses with `Corrupted`.
    pub fn copy_to(
        self: *const Snapshot,
        io: Io,
        dir: Io.Dir,
        name: []const u8,
        sync_policy: file.SyncPolicy,
    ) (Error || error{AlreadyExists})!void {
        assert(name.len >= 1);
        assert(self.lsn < frame.lsn_limit);
        return copy.copy(self, io, dir, name, sync_policy);
    }

    /// The bytes that the last commit with `Transaction.note_set` had, or zeros.
    pub fn note(self: *const Snapshot, io: Io) Error!meta_page.Note {
        assert(self.lsn < frame.lsn_limit);
        const meta = try self.read_meta(io);
        assert(meta.page_count >= meta_page.page_count_min);
        return meta.note;
    }

    /// Writes this commit into `out`, for `Transaction.replace_all` of another store with the same
    /// page size, while others read and write here.
    pub fn write_to(self: *const Snapshot, io: Io, out: *Io.Writer) stream.WriteError!void {
        assert(self.lsn < frame.lsn_limit);
        assert(self.store.page_size >= header.page_size_min);
        return stream.write(self, io, out);
    }

    /// What makes this commit out of the older one `from`, in parts for `Transaction.apply_changes`
    /// of a store that is as `from`, all in one transaction. Only the note is not in it. Both must
    /// be read until `Parts.deinit`, and `from` has to be from before this one: what has changed
    /// since is found in the log, which holds it as long as somebody reads the commit before.
    pub fn changes_since(self: *const Snapshot, io: Io, from: *const Snapshot) Error!changes.Parts {
        assert(self.store == from.store);
        assert(from.lsn <= self.lsn);
        return .init_between(from, self, io);
    }

    /// True while `Store.begin_read` would give no later commit.
    pub fn is_newest(self: *const Snapshot, io: Io) bool {
        const store = self.store;
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);

        assert(self.lsn <= store.committed);
        return self.lsn >= store.snapshots.next;
    }

    /// Every view must be released before.
    pub fn end(self: *Snapshot, io: Io) void {
        const store = self.store;
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);

        assert(self.lsn <= store.committed);
        store.snapshots.end(self.lsn);
        self.* = undefined;
    }
};

pub const Store = struct {
    gpa: Allocator,
    options: Options,
    page_size: u32,
    disk: ?disk_mod.Disk,
    mutex: Io.Mutex,
    /// Held by whoever writes back, or makes a log or an end of one, for as long as that takes. If
    /// somebody needs the turn as well, the turn is first.
    moving: Io.Mutex,
    /// The turn to write was handed on.
    turn: Io.Condition,
    /// Somebody writes, or is about to: see `handed`.
    writing: bool,
    /// Those who wait for the turn, and whether one of them has it without knowing yet. Handing it
    /// on keeps a thread that commits in a loop from taking it again and again.
    waiting: u32,
    handed: bool,
    /// The last commit, on which the next transaction builds. Those after `snapshots.next` are not
    /// durable yet, or whoever made them has not woken up yet.
    committed: Lsn,
    /// What is to be said of the commits after `snapshots.next`, if they were proposed. `lost`
    /// stays until the next one who has the turn has taken them back.
    proposals: enum { none, open, lost },
    /// `settle` or `take_back` was called.
    settled: Io.Condition,
    /// Those who wait until a commit is durable. While there is one the log stays, and what has
    /// become of the commits after `snapshots.next` is not settled.
    finishing: u32,
    /// `finishing` is 0. Only the one who has the turn waits for it.
    finished: Io.Condition,
    snapshots: Snapshots,
    /// The pages, by their ids; as many as a power of two.
    shards: []Shard,
    /// One page of the one who has the turn.
    scratch: []u8,
    /// How long the log may get before a commit tries to write back. Changed atomically by whoever
    /// holds `moving`.
    write_back_at: u64,
    /// The last commit found it that long, and nobody has begun to write back since. Atomic.
    is_log_long: bool,
    stats: Stats,

    /// Opens the store in the file `name` of `dir`, creating it if `options` says so, and brings it
    /// to its last commit if it was not closed. `target` stays where it is, `dir` stays open, and
    /// the file stays locked until `close`. `LogMissing` when commits are in a log that is not
    /// there.
    pub fn open(
        target: *Store,
        io: Io,
        gpa: Allocator,
        dir: Io.Dir,
        name: []const u8,
        options: Options,
    ) Error!void {
        options.check();
        assert(name.len >= 1);
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        try open_mod.open(target, io, gpa, dir, name, options);
        target.check_invariants();
    }

    /// An empty store that never touches a disk and is gone after `close`.
    pub fn open_memory(target: *Store, gpa: Allocator, options: Options) Error!void {
        options.check();
        try open_mod.open_memory(target, gpa, options);
        target.check_invariants();
        assert(target.disk == null);
    }

    /// Writes everything back into the page file, which is then all there is, and frees the rest.
    /// Nobody may be reading or writing. When the disk refuses, the log stays, and the next `open`
    /// takes it from there: no commit is lost.
    pub fn close(self: *Store, io: Io) void {
        assert(self.shards.len >= 1);
        assert(self.committed < frame.lsn_limit);
        _ = self.close_lsn(io);
    }

    /// As `close`, and returns the `lsn` of the first snapshot after the next `open`, if nobody
    /// opens the store before and commits something. For whoever keeps the changes since a commit
    /// and has to know whether there are others.
    pub fn close_lsn(self: *Store, io: Io) Lsn {
        assert(!self.writing);
        assert(self.finishing == 0);
        assert(self.snapshots.oldest() == null);
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        self.take_back(io);
        if (self.proposals == .lost) write_back.drop_lost(self, io);
        var lsn = self.committed;
        if (self.disk) |*disk| {
            write_back.finish(self, io) catch {};
            if (disk.log == null) lsn = disk.pages.log_start_lsn - 1;
            disk.close(io, self.gpa);
        }
        self.deinit_memory();
        assert(lsn < frame.lsn_limit);
        return lsn;
    }

    /// Frees what is in memory.
    pub fn deinit_memory(self: *Store) void {
        assert(!self.writing);
        assert(self.scratch.len == self.page_size);
        for (self.shards) |*shard| shard.deinit(self.gpa);
        self.gpa.free(self.shards);
        self.snapshots.deinit(self.gpa);
        self.gpa.free(self.scratch);
        self.* = undefined;
    }

    pub fn check_invariants(self: *const Store) void {
        assert(self.committed < frame.lsn_limit);
        assert(self.snapshots.next <= self.committed);
        assert(self.scratch.len == self.page_size);
        assert(self.writing or !self.handed);
        assert(self.shards.len <= shards_max);
        assert(!self.handed or self.waiting >= 1);
        if (self.disk) |*disk| disk.check_invariants();
    }

    /// The last commit whose `Transaction.commit` has returned, or a later one that is as durable,
    /// for as long as `Snapshot.end` is not called.
    pub fn begin_read(self: *Store, io: Io) error{OutOfMemory}!Snapshot {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const lsn = self.snapshots.next;
        assert(lsn >= frame.lsn_first);
        try self.snapshots.begin(self.gpa, lsn);
        assert(self.snapshots.oldest().? <= lsn);
        return .{ .store = self, .lsn = lsn };
    }

    /// As `begin_read`, but at the commit that a transaction would build on now, and waits until
    /// that is durable. For somebody who reads first and writes later, if nobody else has.
    pub fn begin_read_last(self: *Store, io: Io) Error!Snapshot {
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        const snapshot: Snapshot = begin: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);

            const lsn = self.committed;
            assert(lsn >= self.snapshots.next);
            try self.snapshots.begin(self.gpa, lsn);
            // The log can go when it has only what everybody may see, and nobody waits.
            if (lsn == self.snapshots.next) return .{ .store = self, .lsn = lsn };
            self.finishing += 1;
            break :begin .{ .store = self, .lsn = lsn };
        };
        assert(snapshot.lsn >= frame.lsn_first);
        const result = self.sync_upto(io, snapshot.lsn);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        // Whoever takes the lost commits back must not find a reader there.
        if (result) |_| {} else |_| self.snapshots.end(snapshot.lsn);
        self.note_finished(io, snapshot.lsn, result);
        try result;
        return snapshot;
    }

    /// Begins the one transaction that may write, on top of the last commit. Waits for its turn up
    /// to `timeout`, then `Timeout`; `Canceled` when the task is. `target` stays where it is until
    /// `commit` or `rollback`.
    ///
    /// That last commit may be on its way to the disk still. `Transaction.commit` waits for both,
    /// but whoever tells somebody before what the transaction has read calls
    /// `Transaction.await_base` first: a power cut can still take it away.
    pub fn begin_write(
        self: *Store,
        target: *Transaction,
        io: Io,
        timeout: Io.Timeout,
    ) Error!void {
        try self.take_turn(io, timeout);
        errdefer self.end_turn(io);

        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        try self.make_ready(io);
        try target.begin(io, self);
        assert(self.writing);
    }

    /// For the one who has the turn: what it would build on is there, or may still come to be.
    fn make_ready(self: *Store, io: Io) Error!void {
        assert(self.writing);
        const has_failed = if (self.on_disk()) |disk| disk.has_failed() else false;
        // Whoever has proposed something finds out, and says so.
        if (has_failed) self.await_settled(io, self.committed) catch {};
        if (self.are_lost(io)) write_back.drop_lost(self, io);
        // A sync has failed: before anything new is written, the old has to be safe.
        if (has_failed) try write_back.repair(self, io);
        assert(self.writing);
    }

    /// Moves what is in the log into the page file, as far as the readers let it.
    pub fn checkpoint(self: *Store, io: Io) Error!void {
        try self.take_turn(io, .none);
        defer self.end_turn(io);

        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        const disk = self.on_disk() orelse return;
        self.await_settled(io, self.committed) catch {};
        const has_failed = disk.has_failed();
        try self.make_ready(io);
        if (has_failed) return; // The page file has everything.
        try write_back.advance(self, io);
        assert(!disk.failed);
    }

    /// Whether a commit has found the log long since the last call of `write_back_log`.
    pub fn is_write_back_due(self: *const Store) bool {
        assert(self.shards.len >= 1);
        assert(self.options.write_back_bytes >= 1);
        return @atomicLoad(bool, &self.is_log_long, .acquire);
    }

    /// Moves what is in a log that has become long into the page file, as far as the readers let it
    /// and beside whoever reads and writes. Returns at once if the log is short, or if another call
    /// is at work. `Stats.write_back_error` says how the last one that did anything has ended.
    pub fn write_back_log(self: *Store, io: Io) void {
        assert(self.shards.len >= 1);
        if (self.on_disk() == null) return;
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        write_back.if_long(self, io);
        assert(self.options.write_back_bytes >= 1);
    }

    /// Every commit that was there when this was called is on the disk when it returns. Others may
    /// read and write meanwhile, and nobody waits for the turn.
    pub fn sync(self: *Store, io: Io) Error!void {
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        const disk = self.on_disk() orelse return;
        // While it is held the log stays.
        disk.log_use.lockUncancelable(io);
        defer disk.log_use.unlock(io);

        self.mutex.lockUncancelable(io);
        // What is held is not in the log.
        const committed = if (self.proposals == .none) self.committed else self.snapshots.next;
        self.mutex.unlock(io);
        assert(committed >= frame.lsn_first);
        assert(committed < frame.lsn_limit);
        try disk.sync_commits(io, committed);
    }

    /// For whoever `finishing` counts, or who has the turn: commit `lsn` is durable, if commits
    /// have to be here.
    fn sync_upto(self: *Store, io: Io, lsn: Lsn) Error!void {
        assert(lsn < frame.lsn_limit);
        assert(self.shards.len >= 1);
        try self.await_settled(io, lsn);
        if (!self.options.is_commit_synced) return;
        const disk = self.on_disk() orelse return;
        return disk.sync_commits(io, lsn);
    }

    // ── Commits that others have to agree to ──

    /// The proposed commits up to the one at `lsn` count: they are in the log when this returns,
    /// and everybody sees them. Does not wait for the turn. One call at a time, `take_back`
    /// included.
    /// After an error no more than before counts, and `take_back` has to follow.
    pub fn settle(self: *Store, io: Io, lsn: Lsn) Error!void {
        assert(lsn >= frame.lsn_first);
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        if (self.on_disk()) |disk| {
            try disk.release_held(io, self.gpa, lsn);
            _ = write_back.note_long(self);
        }
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        assert(self.proposals == .open);
        assert(lsn > self.snapshots.next);
        assert(lsn <= self.committed);
        self.snapshots.advance(lsn);
        if (lsn == self.committed) self.proposals = .none;
        self.settled.broadcast(io);
    }

    /// The proposed commits that `settle` was not told of do not count, nor does any that is built
    /// on them. Whoever waits for one finds out, and the next one who has the turn begins where the
    /// last commit is that counts.
    pub fn take_back(self: *Store, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        assert(self.snapshots.next <= self.committed);
        if (self.proposals == .none) return;
        assert(self.snapshots.next < self.committed);
        self.proposals = .lost;
        self.settled.broadcast(io);
    }

    /// Returns once commit `lsn` counts, which is so at once unless it was proposed. `Failed` if it
    /// was taken back.
    pub fn await_settled(self: *Store, io: Io, lsn: Lsn) Error!void {
        assert(lsn >= 1);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        assert(lsn <= self.committed);
        while (lsn > self.snapshots.next) {
            switch (self.proposals) {
                .none => return,
                .open => self.settled.waitUncancelable(io, &self.mutex),
                .lost => return error.Failed,
            }
        }
    }

    /// For the one who has the turn, before it proposes something on top of commit `base`: that one
    /// was proposed too, or everybody may see it. Otherwise `take_back` would have to tell the two
    /// apart, and whoever has made it would hear that it is lost.
    pub fn await_unproposed(self: *Store, io: Io, base: Lsn) Error!void {
        assert(self.writing);
        self.mutex.lockUncancelable(io);
        const is_needed = self.proposals == .none and self.snapshots.next < base;
        self.mutex.unlock(io);
        if (is_needed) try self.await_base(io, base);
        assert(base <= self.committed);
    }

    /// For the one who has the turn: whether what it would build on was taken back.
    pub fn are_lost(self: *Store, io: Io) bool {
        assert(self.writing);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.proposals == .lost) assert(self.snapshots.next < self.committed);
        return self.proposals == .lost;
    }

    /// The disk, or null for a store in memory. To compare `disk` itself with null may read all of
    /// it, which others change meanwhile.
    pub fn on_disk(self: *Store) ?*disk_mod.Disk {
        assert(self.shards.len >= 1);
        assert(self.page_size >= header.page_size_min);
        return if (self.disk) |*disk| disk else null;
    }

    /// Commit `lsn`, which `finishing` counts, is made durable and seen by everybody. After an
    /// error it is lost, but that shows only once somebody has begun to write.
    pub fn finish_commit(self: *Store, io: Io, lsn: Lsn) Error!void {
        assert(lsn >= 1);
        const result = self.sync_upto(io, lsn);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        self.note_finished(io, lsn, result);
        return result;
    }

    /// Under the mutex: one of those that `finishing` counts knows what has become of `lsn`.
    fn note_finished(self: *Store, io: Io, lsn: Lsn, result: Error!void) void {
        assert(self.finishing >= 1);
        assert(lsn <= self.committed);
        if (result) |_| self.snapshots.advance(lsn) else |_| {}
        self.finishing -= 1;
        if (self.finishing == 0) self.finished.signal(io);
    }

    /// For the one who has the turn, after a failed sync or `take_back`: once all who have waited
    /// know, the last commit is the last one that everybody may see. Returns that.
    pub fn forget_lost(self: *Store, io: Io) Lsn {
        assert(!self.handed);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        assert(self.proposals == .lost or self.disk.?.failed);

        while (self.finishing > 0) self.finished.waitUncancelable(io, &self.mutex);
        assert(self.snapshots.next <= self.committed);
        self.committed = self.snapshots.next; // From here on nobody has to wait for it.
        self.proposals = .none;
        return self.committed;
    }

    /// For the one who has the turn: the commit it builds on is durable, and everybody may see it.
    pub fn await_base(self: *Store, io: Io, base: Lsn) Error!void {
        assert(self.writing);
        assert(base == self.committed);
        try self.sync_upto(io, base);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        self.snapshots.advance(base);
        assert(self.snapshots.next == base);
    }

    fn take_turn(self: *Store, io: Io, timeout: Io.Timeout) Error!void {
        const deadline = timeout.toDeadline(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (!self.writing) {
            assert(!self.handed);
            self.writing = true;
            return;
        }
        self.waiting += 1;
        defer self.waiting -= 1;
        while (true) {
            const result = self.turn.waitTimeout(io, &self.mutex, deadline);
            assert(self.writing);
            if (self.handed) { // Also for one who has just given up waiting: somebody must take it.
                self.handed = false;
                return;
            }
            result catch |err| return errors.map(err);
        }
    }

    /// Hands the turn to one who waits for it, if there is one.
    pub fn end_turn(self: *Store, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        assert(self.writing);
        assert(!self.handed);
        if (self.waiting > 0) {
            self.handed = true;
            self.turn.signal(io);
        } else self.writing = false;
    }

    /// The part of the store that page `id` belongs to.
    pub fn shard_of(self: *Store, id: u32) *Shard {
        assert(std.math.isPowerOfTwo(self.shards.len));
        assert(id >= 1);
        return &self.shards[id & (self.shards.len - 1)];
    }

    /// Page `id` as a reader at commit `upto` sees it, pinned in the cache.
    pub fn read(self: *Store, io: Io, id: u32, upto: Lsn) Error!View {
        assert(upto < frame.lsn_limit);
        if (id == 0) return error.Corrupted; // Not a page of a caller, whatever it has read.
        return self.shard_of(id).read(io, self.gpa, self.on_disk(), id, upto);
    }

    pub fn release(self: *Store, io: Io, view: View) void {
        assert(view.slot != slot_none);
        assert(view.bytes.len == self.page_size);
        self.shard_of(view.id).release(io, self.gpa, view);
    }

    /// True when no commit has ever written page `id`. For the one who has the turn.
    pub fn is_unwritten(self: *Store, io: Io, id: u32) Error!bool {
        assert(self.writing);
        const disk = &self.disk.?;
        const shard = self.shard_of(id);
        shard.lock(io);
        const version = shard.versions.find(id, self.committed);
        shard.unlock(io);
        if (version != null) return false;
        assert(self.scratch.len == self.page_size);
        const place = disk.locate(io, id, null) catch return true; // Past the end of the file.
        return disk.is_blank(io, place.pages, self.scratch);
    }

    /// What happened since `open`, for whoever watches a database. Any thread may ask, whatever the
    /// others do.
    pub fn watch(self: *Store, io: Io) Watched {
        assert(self.shards.len >= 1);
        var watched: Watched = .{
            .commits = @atomicLoad(u64, &self.stats.commits, .monotonic),
            .write_backs = @atomicLoad(u64, &self.stats.write_backs, .monotonic),
            .pages_written_back = @atomicLoad(u64, &self.stats.pages_written_back, .monotonic),
        };
        for (self.shards) |*shard| {
            shard.lock(io);
            defer shard.unlock(io);

            watched.cache_hits += shard.reads.hits;
            watched.cache_misses += shard.reads.misses;
        }
        return watched;
    }

    /// Versions in the log, of all pages. For tests, while nobody writes.
    pub fn versions_count(self: *Store, io: Io) u32 {
        assert(self.shards.len >= 1);
        var count: u32 = 0;
        for (self.shards) |*shard| {
            shard.lock(io);
            defer shard.unlock(io);

            count += shard.versions.count;
        }
        return count;
    }
};

test {
    _ = @import("store_test.zig"); // Contract tests live in their own files (800-line limit).
    _ = @import("log_files_test.zig");
    _ = @import("group_test.zig");
    _ = @import("propose_test.zig");
}
