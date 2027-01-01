//! The transaction that writes (ADR-0006 section 6). There is one at a time; `Store.begin_write`
//! gives it out, `commit` or `rollback` ends it.
//!
//! The first change of a page makes a copy that only this transaction sees, so nobody else ever
//! meets a page that is half changed, and `rollback` frees the copies and is done. `commit` puts
//! the copies into the log, where they become versions that the next transaction builds on, gives
//! the turn away and waits for the disk; only then do readers see them. So one sync does for all
//! who commit while the one before is under way.
//!
//! More changed pages than `Options.transaction_pages_max` wait in the log: `spill` puts them there
//! before the commit, in frames that count for nothing unless a commit names them. A page that is
//! needed again is read back, and written once more if it changes again.
//!
//! Free pages: ids that nobody uses are in the trunk list of `page/freelist.zig`, whose pages
//! change like any other here, with the head in the meta page. So allocating and freeing roll back
//! too.
//!
//! Errors: a call that fails leaves the pages it was given as they were, but a caller that was in
//! the middle of changing several must roll back, or go back to a savepoint. After a `commit` that
//! failed, `rollback` is the only call left.
//! Allocation: one buffer per changed page and the table of them, from the store's `gpa`.
//! Thread-safety: one thread at a time.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const header = @import("../page/header.zig");
const freelist = @import("../page/freelist.zig");
const frame = @import("../wal/frame.zig");
const changes = @import("changes.zig");
const disk_mod = @import("disk.zig");
const errors = @import("errors.zig");
const Meta = @import("meta.zig").Meta;
const meta_page = @import("meta.zig");
const savepoint = @import("savepoint.zig");
const store_mod = @import("store.zig");
const stream = @import("stream.zig");
const write_back = @import("write_back.zig");

const Lsn = frame.Lsn;
const Error = errors.Error;
const Store = store_mod.Store;
const View = store_mod.View;
const Image = disk_mod.Image;

/// A page this transaction has changed.
pub const Page = struct {
    /// Empty while the page is only in the log.
    bytes: []u8,
    /// The last image of it that this transaction put into the log, or 0.
    at: Lsn,
    /// `bytes` is newer than that image, or there is none.
    dirty: bool,
    pins: u32,
    /// The savepoint it was last changed under; see `savepoint.zig`.
    level: u32,
    /// The place of the last content that a savepoint has kept of it, counted from 1, or 0.
    undo: u32,
    /// It was made out of zeros, perhaps because the last commit does not use it. So what the last
    /// commit has there says nothing (`changes.zig`).
    is_blank: bool,
};

/// A page held for changing.
pub const Edit = struct {
    id: u32,
    /// The whole page; the caller's part begins at `store.page_header_size`.
    bytes: []u8,
};

const State = enum {
    open,
    /// It has the turn still, but can only be rolled back.
    failed,
    /// `commit_start` has given the turn away.
    started,
    /// Its commit has not got to the disk.
    lost,
    done,
};

pub const Transaction = struct {
    store: *Store,
    /// The commit it builds on.
    base: Lsn,
    meta: Meta,
    pages: std.AutoHashMapUnmanaged(u32, Page),
    /// Pages with bytes in memory.
    resident: u32,
    /// The first frame with an image of this transaction, or 0.
    first_lsn: Lsn,
    points: savepoint.Points,
    /// Its commit, or the one it builds on if it has changed nothing, once it is `started`.
    lsn: Lsn,
    /// It waits for `Store.settle`.
    is_proposed: bool,
    /// Its commit has found that the log is long, and whoever commits has to write it back.
    writes_back: bool,
    state: State,

    /// For `Store.begin_write`.
    pub fn begin(self: *Transaction, io: Io, store: *Store) Error!void {
        assert(store.writing);
        const base = store.committed; // Only the one who has the turn changes it.
        const view = try store.read(io, @backingInt(meta_page.id), base);
        defer store.release(io, view);

        self.* = .{
            .store = store,
            .base = base,
            .meta = try Meta.decode(view.bytes),
            .pages = .empty,
            .resident = 0,
            .first_lsn = 0,
            .points = .empty,
            .lsn = 0,
            .is_proposed = false,
            .writes_back = false,
            .state = .open,
        };
        assert(self.meta.page_count >= meta_page.page_count_min);
    }

    /// Page `id` with the changes of this transaction, to be released. A later `write` of the page
    /// gives it other bytes, so whoever holds this view then has the old ones.
    pub fn read(self: *Transaction, io: Io, id: u32) Error!View {
        assert(self.state == .open);
        if (id >= self.meta.page_count) return error.Corrupted; // A link to nowhere.
        const page = self.pages.getPtr(id) orelse return self.store.read(io, id, self.base);
        try self.fetch(io, id, page);
        page.pins += 1;
        assert(page.bytes.len == self.store.page_size);
        return .{ .id = id, .bytes = page.bytes, .slot = store_mod.slot_none };
    }

    /// Page `id` as it was at savepoint `level`, which is still there, to be released. It had to be
    /// in use then, and must not be changed while it is held. So one part of a program can go on
    /// reading what it began with while another part changes it.
    pub fn read_at(self: *Transaction, io: Io, id: u32, level: u32) Error!View {
        assert(self.state == .open);
        assert(level >= 1);
        if (id >= self.points.marks.items[level - 1].page_count) return error.Corrupted;
        const page = self.pages.getPtr(id) orelse return self.store.read(io, id, self.base);
        const before = self.points.find(page, level) orelse return self.read(io, id);
        if (before.* == .committed) return self.store.read(io, id, self.base);
        if (before.* == .logged) {
            const bytes = try self.store.gpa.alloc(u8, self.store.page_size);
            errdefer self.store.gpa.free(bytes);
            try self.read_image(io, id, before.logged, bytes);
            before.* = .{ .bytes = bytes };
        }
        page.pins += 1; // Nobody can go back to a savepoint now, which would free the bytes.
        return .{ .id = id, .bytes = before.bytes, .slot = store_mod.slot_none };
    }

    /// Page `id` to be changed in place, and released.
    pub fn write(self: *Transaction, io: Io, id: u32) Error!Edit {
        assert(self.state == .open);
        assert(id != @backingInt(meta_page.id)); // It changes with `create` and `free`.
        if (id >= self.meta.page_count) return error.Corrupted;
        if (self.pages.getPtr(id)) |page| {
            try self.fetch(io, id, page);
            try self.points.before_change(self, id, page);
        } else {
            const view = try self.store.read(io, id, self.base);
            defer self.store.release(io, view);

            const page = try self.add(io, id);
            @memcpy(page.bytes, view.bytes);
        }
        return self.pin(id);
    }

    pub fn release(self: *Transaction, io: Io, view: View) void {
        assert(self.state == .open);
        if (view.slot != store_mod.slot_none) return self.store.release(io, view);
        const page = self.pages.getPtr(view.id).?;
        assert(page.pins >= 1);
        assert(view.bytes.len == self.store.page_size);
        page.pins -= 1;
    }

    pub fn release_edit(self: *Transaction, edit: Edit) void {
        const page = self.pages.getPtr(edit.id).?;
        assert(page.pins >= 1);
        assert(page.bytes.ptr == edit.bytes.ptr);
        page.pins -= 1;
    }

    /// A page that nobody uses, zeroed, to be filled and released. `NoSpaceLeft` when the store has
    /// `Options.page_count_max` pages already.
    pub fn create(self: *Transaction, io: Io, page_type: u8) Error!Edit {
        assert(self.state == .open);
        assert(page_type >= store_mod.page_type_min);
        const id = try self.allocate(io);
        const edit = try self.blank(io, id);
        header.poke_type(edit.bytes, @fromBackingInt(page_type));
        return edit;
    }

    /// Nobody uses page `id` any more. It must not be held.
    pub fn free(self: *Transaction, io: Io, id: u32) Error!void {
        assert(self.state == .open);
        assert(id >= store_mod.page_id_first);
        assert(id < self.meta.page_count);
        const page_id: header.Id = @fromBackingInt(id);
        const head = self.meta.free_head orelse return self.free_first(io, page_id, null);
        const view = try self.read(io, @backingInt(head));
        const is_full = freelist.is_full(view.bytes);
        self.release(io, view);
        if (is_full) return self.free_first(io, page_id, head);
        const trunk = try self.write(io, @backingInt(head));
        defer self.release_edit(trunk);

        const freed = freelist.free(head, trunk.bytes, page_id, self.store.scratch, 0) catch |err| {
            return errors.map(err);
        };
        assert(freed.written == .head_page);
        self.meta.free_count += 1;
        self.forget(id);
    }

    /// Page `id` becomes the first trunk of the list, before `next`.
    fn free_first(self: *Transaction, io: Io, id: header.Id, next: ?header.Id) Error!void {
        const edit = try self.blank(io, @backingInt(id));
        defer self.release_edit(edit);

        freelist.format_trunk(edit.bytes, id, next, 0);
        self.meta.free_head = id;
        self.meta.free_count += 1;
        assert(self.meta.free_count <= self.meta.page_count);
    }

    /// The content of a page that was freed does not matter, unless a savepoint may want it back.
    fn forget(self: *Transaction, id: u32) void {
        const page = self.pages.get(id) orelse return;
        assert(page.pins == 0);
        if (self.points.level() > 0) return;
        if (page.bytes.len > 0) self.drop_bytes(self.pages.getPtr(id).?);
        assert(self.pages.remove(id));
    }

    /// The id of a page that nobody uses, whose bytes are still what they were.
    fn allocate(self: *Transaction, io: Io) Error!u32 {
        const page_count = self.meta.page_count;
        const head = self.meta.free_head orelse {
            if (page_count >= self.store.options.page_count_max) return error.NoSpaceLeft;
            self.meta.page_count += 1;
            return page_count;
        };
        const trunk = try self.write(io, @backingInt(head));
        defer self.release_edit(trunk);

        const popped = freelist.allocate(head, trunk.bytes, 0) catch |err| return errors.map(err);
        const id = @backingInt(popped.id.?);
        const next: u32 = if (popped.head) |next| @backingInt(next) else 0;
        if (id < store_mod.page_id_first or id >= page_count) return error.Corrupted;
        if (next == @backingInt(meta_page.id) or next >= page_count) return error.Corrupted;
        self.meta.free_head = popped.head;
        self.meta.free_count -= 1;
        if ((self.meta.free_head == null) != (self.meta.free_count == 0)) return error.Corrupted;
        assert(id != @backingInt(meta_page.id));
        return id;
    }

    /// Page `id` with nothing in it, whatever it was before, held.
    pub fn blank(self: *Transaction, io: Io, id: u32) Error!Edit {
        assert(id >= 1);
        if (self.pages.getPtr(id)) |page| {
            try self.points.before_change(self, id, page);
            if (page.bytes.len == 0) try self.give_bytes(page);
        } else _ = try self.add(io, id);
        const edit = self.pin(id);
        @memset(edit.bytes, 0);
        self.pages.getPtr(id).?.is_blank = true;
        assert(edit.id == id);
        return edit;
    }

    fn pin(self: *Transaction, id: u32) Edit {
        const page = self.pages.getPtr(id).?;
        assert(page.bytes.len == self.store.page_size);
        assert(page.level == self.points.level());
        page.dirty = true;
        page.pins += 1;
        return .{ .id = id, .bytes = page.bytes };
    }

    /// A buffer for page `id`, which this transaction has not changed yet.
    fn add(self: *Transaction, io: Io, id: u32) Error!*Page {
        assert(self.pages.get(id) == null);
        try self.make_room(io);
        try self.pages.ensureUnusedCapacity(self.store.gpa, 1);
        var page: Page = .{
            .bytes = &.{},
            .at = 0,
            .dirty = true,
            .pins = 0,
            .level = self.points.level(),
            .undo = 0,
            .is_blank = false,
        };
        try self.give_bytes(&page);
        errdefer self.drop_bytes(&page);

        page.undo = try self.points.note_new(self.store.gpa, id);
        self.pages.putAssumeCapacityNoClobber(id, page);
        return self.pages.getPtr(id).?;
    }

    /// Makes sure that the bytes of a changed page are in memory.
    fn fetch(self: *Transaction, io: Io, id: u32, page: *Page) Error!void {
        if (page.bytes.len > 0) return;
        assert(page.pins == 0);
        assert(!page.dirty);
        assert(page.at != 0);
        try self.make_room(io); // Changes no entry's place: nothing is added.
        try self.give_bytes(page);
        errdefer self.drop_bytes(page);

        try self.read_image(io, id, page.at, page.bytes);
    }

    /// Reads an image that this transaction has put into the log, or behind it.
    pub fn read_image(self: *Transaction, io: Io, id: u32, at: Lsn, buf: []u8) Error!void {
        assert(at >= self.first_lsn);
        assert(buf.len == self.store.page_size);
        const disk = &self.store.disk.?;
        const place = try disk.locate(io, id, at);
        try disk.read(io, id, place, buf);
    }

    pub fn give_bytes(self: *Transaction, page: *Page) Error!void {
        assert(page.bytes.len == 0);
        page.bytes = try self.store.gpa.alloc(u8, self.store.page_size);
        self.resident += 1;
        assert(page.bytes.len == self.store.page_size);
    }

    pub fn drop_bytes(self: *Transaction, page: *Page) void {
        assert(page.bytes.len == self.store.page_size);
        assert(page.pins == 0);
        self.store.gpa.free(page.bytes);
        page.bytes = &.{};
        assert(self.resident >= 1);
        self.resident -= 1;
    }

    /// Puts changed pages into the log when there are too many in memory.
    fn make_room(self: *Transaction, io: Io) Error!void {
        if (self.resident < self.store.options.transaction_pages_max) return;
        if (self.store.on_disk() == null) return; // There is no other place.
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        const resident_before = self.resident;
        // The log goes on only behind commits that count.
        try self.store.await_settled(io, self.base);
        try self.log_pages(io, .not_held, .log);
        var it = self.pages.valueIterator();
        while (it.next()) |page| {
            if (page.bytes.len == 0 or page.pins > 0) continue;
            assert(!page.dirty);
            self.drop_bytes(page);
        }
        self.store.stats.pages_spilled += resident_before - self.resident;
        assert(self.resident <= resident_before);
    }

    const Which = enum { all, not_held };

    /// Puts the changed pages into the log that are not there as they are now, or behind it.
    fn log_pages(self: *Transaction, io: Io, which: Which, where: disk_mod.Where) Error!void {
        const gpa = self.store.gpa;
        const disk = &self.store.disk.?;
        var images: std.ArrayList(Image) = .empty;
        defer images.deinit(gpa);

        var it = self.pages.iterator();
        while (it.next()) |entry| {
            const page = entry.value_ptr;
            if (!page.dirty) continue;
            if (which == .not_held and page.pins > 0) continue;
            assert(page.bytes.len == self.store.page_size);
            try images.append(gpa, .{ .id = entry.key_ptr.*, .bytes = page.bytes });
        }
        if (images.items.len == 0) return;
        std.mem.sort(Image, images.items, {}, id_less);
        if (disk.failed) return error.Failed;
        if (disk.log == null) {
            self.store.moving.lockUncancelable(io);
            defer self.store.moving.unlock(io);
            try disk.start_log(io, gpa);
        }
        var rest: []const Image = images.items;
        while (rest.len > 0) {
            const appended = try disk.append_images(io, gpa, where, rest);
            assert(appended.count >= 1);
            if (self.first_lsn == 0) self.first_lsn = appended.lsn;
            for (rest[0..appended.count], 0..) |image, position| {
                const page = self.pages.getPtr(image.id).?;
                const size = self.store.page_size;
                page.at = disk_mod.image_at(appended.lsn, size, @intCast(position));
                page.dirty = false;
            }
            rest = rest[appended.count..];
        }
    }

    /// Bytes that go with this commit, and stay until a later one has others: `Snapshot.note`.
    pub fn note_set(self: *Transaction, note: meta_page.Note) void {
        assert(self.state == .open);
        assert(self.meta.page_count >= meta_page.page_count_min);
        self.meta.note = note;
    }

    /// Appends to `out` what this transaction has changed until now, but for the note, for
    /// `apply_changes` in a store with the same content. Nothing may be held. Returns false and
    /// appends nothing if nothing has changed. `ChangesTooLong` for more than `bytes_max`, and
    /// then `out` has some of it.
    pub fn write_changes(
        self: *Transaction,
        io: Io,
        gpa: std.mem.Allocator,
        out: *std.ArrayList(u8),
        bytes_max: usize,
    ) changes.WriteError!bool {
        assert(self.state == .open);
        assert(bytes_max >= 1);
        return changes.write(self, io, gpa, out, bytes_max);
    }

    /// As `write_changes`, for more than fits in one piece: each call of `next` appends a part. The
    /// transaction must stay as it is until `deinit`.
    pub fn changes_in_parts(self: *Transaction) Error!changes.Parts {
        assert(self.state == .open);
        assert(self.meta.page_count >= meta_page.page_count_min);
        return .init(self);
    }

    /// Makes the changes that `write_changes` has written, in a transaction that has made none, or
    /// those of one part of `changes_in_parts` after the other. `Corrupted` if this store did not
    /// have the same content before. After an error only `rollback` is left.
    pub fn apply_changes(self: *Transaction, io: Io, bytes: []const u8) Error!void {
        assert(self.state == .open);
        assert(self.points.level() == 0);
        errdefer self.state = .failed;
        return changes.apply(self, io, bytes);
    }

    /// Makes this store what `Snapshot.write_to` has written of another one, the note included, in
    /// a transaction that has changed nothing. Who reads the last commit goes on reading it. After
    /// an error only `rollback` is left.
    pub fn replace_all(self: *Transaction, io: Io, source: *Io.Reader) stream.ReadError!void {
        assert(self.state == .open);
        assert(self.pages.count() == 0);
        errdefer self.state = .failed;
        return stream.read(self, io, source);
    }

    /// Returns once the commit that this transaction builds on is durable. Whoever tells somebody
    /// what the transaction has read, before it is committed, has to wait for that. After an error
    /// it has read what never came to be, and only `rollback` is left.
    pub fn await_base(self: *Transaction, io: Io) Error!void {
        assert(self.state == .open or self.state == .failed);
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        errdefer self.state = .failed;
        assert(self.store.writing);
        return self.store.await_base(io, self.base);
    }

    /// Makes the changes durable and visible, all or none, and ends the transaction. Nothing may be
    /// held. On error nobody sees them and the transaction still has to be rolled back. After any
    /// error but `NoSpaceLeft` and `OutOfMemory` a crash before the next `begin_write` that
    /// succeeds may still bring them back, because the disk did not say what it has. With
    /// `Options.is_commit_synced` off they are durable only after `Store.sync`.
    pub fn commit(self: *Transaction, io: Io) Error!void {
        try self.commit_start(io);
        return self.commit_finish(io);
    }

    /// The first half of `commit`, which gives the turn to whoever waits for it: the next
    /// transaction builds on this one, but readers do not see it yet. `commit_finish` has to follow
    /// soon, since after a failure `begin_write` waits for it. On error only `rollback` is left.
    pub fn commit_start(self: *Transaction, io: Io) Error!void {
        assert(self.store.writing);
        try self.start(io, .log);
        assert(self.state == .started);
    }

    /// For a caller of `propose` that holds something meanwhile which `Store.settle` waits for.
    /// Unless fewer than `pages_max` changed pages are in memory, puts them into the log, as soon
    /// as the commit that this one builds on counts. So `propose` waits for nobody afterwards, and
    /// has little that it must keep in memory. `Failed` if that commit was taken back.
    pub fn log_ahead(self: *Transaction, io: Io, pages_max: u32) Error!void {
        assert(pages_max >= 1);
        if (self.state != .open) return error.Failed;
        if (self.store.on_disk() == null) return;
        if (self.resident < @min(pages_max, self.store.options.transaction_pages_max)) return;
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        errdefer self.state = .failed;
        try self.store.await_settled(io, self.base);
        try self.log_pages(io, .all, .log);
        assert(self.first_lsn > 0);
    }

    /// Whether the commit that this one builds on was taken back. Then all that it has read never
    /// came to be, and only `rollback` is left.
    pub fn has_lost_base(self: *Transaction, io: Io) bool {
        assert(self.state == .open or self.state == .failed);
        assert(self.base == self.store.committed);
        return self.store.are_lost(io);
    }

    /// As `commit_start`, for a commit that counts only once somebody else has it too (ADR-0007
    /// section 5). It is `lsn`, and `commit_finish` waits until `Store.settle` says that it counts,
    /// or `Store.take_back` that it does not. Until then it is nowhere but in memory, and the next
    /// transactions build on it. Only with `Options.is_commit_synced` off, for a commit that the
    /// others have must not be lost because this disk fails.
    pub fn propose(self: *Transaction, io: Io) Error!void {
        assert(self.store.writing);
        if (self.store.on_disk() != null) assert(!self.store.options.is_commit_synced);
        try self.start(io, .held);
        assert(self.state == .started);
    }

    fn start(self: *Transaction, io: Io, where: disk_mod.Where) Error!void {
        if (self.state != .open) return error.Failed;
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        errdefer self.state = .failed;
        const store = self.store;
        switch (where) {
            .log => try store.await_settled(io, self.base),
            .held => try store.await_unproposed(io, self.base),
        }
        try self.write_meta(io);
        const has_changes = self.pages.count() > 0;
        if (has_changes) {
            errdefer if (where == .held) self.unhold(io);
            if (store.on_disk() != null) try self.log_pages(io, .all, where);
            try self.reserve(io); // From the commit frame on nothing may fail for lack of memory.
            self.lsn = if (store.on_disk()) |disk| switch (where) {
                .log => try disk.append_commit(io, store.gpa, self.first_lsn),
                .held => try disk.hold_commit(io, store.gpa, self.first_lsn),
            } else store.committed + 1;
        } else self.lsn = self.base;
        self.is_proposed = has_changes and where == .held;
        self.publish(io);
        self.writes_back = has_changes and where == .log and write_back.note_length(store);
        self.points.deinit(store.gpa);
        self.state = .started;
        store.end_turn(io);
    }

    /// The commit has failed, so what it has put behind the log goes. All that was held before is
    /// of commits up to `base`.
    fn unhold(self: *Transaction, io: Io) void {
        const store = self.store;
        assert(store.writing);
        assert(self.base == store.committed);
        const disk = store.on_disk() orelse return;
        disk.drop_held(io, store.gpa, self.base + 1);
    }

    /// The second half: waits until the changes are durable, and with them all that was committed
    /// before, and lets everybody see them. Others may write meanwhile. After an error they are
    /// lost, as is every commit that was built on them, and `rollback` is left to do. A commit that
    /// has found the log long writes it back at the end, still beside others.
    pub fn commit_finish(self: *Transaction, io: Io) Error!void {
        assert(self.state == .started);
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        errdefer self.state = .lost;
        const store = self.store;
        assert(self.lsn >= self.base);
        assert(self.resident == 0);
        try store.finish_commit(io, self.lsn);
        var ids = self.pages.keyIterator();
        while (ids.next()) |id| {
            const shard = store.shard_of(id.*);
            shard.lock(io);
            defer shard.unlock(io);

            write_back.drop_unseen(store, io, shard, id.*);
        }
        self.pages.deinit(store.gpa);
        self.state = .done;
        // `Store.settle` has noted it for one that was proposed.
        if (self.is_proposed and store.options.write_back_by == .committer) {
            self.writes_back = store.is_write_back_due();
        }
        if (self.writes_back) write_back.if_long(store, io);
    }

    /// Room for the changed pages, in the shards they belong to.
    fn reserve(self: *Transaction, io: Io) Error!void {
        const store = self.store;
        assert(self.pages.count() >= 1);
        assert(store.shards.len <= store_mod.shards_max);
        var counts: [store_mod.shards_max]u32 = @splat(0);
        var it = self.pages.keyIterator();
        while (it.next()) |id| counts[store.shard_of(id.*) - store.shards.ptr] += 1;
        for (store.shards, counts[0..store.shards.len]) |*shard, count| {
            shard.lock(io);
            defer shard.unlock(io);

            try shard.versions.reserve(store.gpa, count);
            try shard.frames.reserve(store.gpa, count);
        }
    }

    /// The changes, if there are any, are what the next transaction builds on, and what readers may
    /// see from now on or once `finish_commit` is through.
    fn publish(self: *Transaction, io: Io) void {
        const store = self.store;
        assert(self.lsn >= store.committed);
        var it = self.pages.iterator();
        while (it.next()) |entry| {
            assert(self.lsn > store.committed);
            self.publish_page(io, self.lsn, entry.key_ptr.*, entry.value_ptr);
        }
        assert(self.resident == 0);
        if (self.lsn > store.committed) store.stats.count(.commits, 1);
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);

        store.committed = self.lsn; // Until here nobody has looked for the new versions.
        store.finishing += 1;
        // If those before it are lost, so is this one.
        if (self.is_proposed and store.proposals == .none) store.proposals = .open;
    }

    fn publish_page(self: *Transaction, io: Io, lsn: Lsn, id: u32, page: *Page) void {
        const store = self.store;
        assert(page.pins == 0);
        assert(page.at != 0 or store.on_disk() == null); // On a disk every version is in the log.
        const shard = store.shard_of(id);
        shard.lock(io);
        defer shard.unlock(io);

        shard.versions.add(id, lsn, page.at);
        if (page.bytes.len == 0) return;
        shard.frames.adopt(store.gpa, .{ .id = id, .lsn = lsn }, page.bytes);
        page.bytes = &.{};
        assert(self.resident >= 1);
        self.resident -= 1;
    }

    /// The meta page changes with the ids that were allocated or freed.
    fn write_meta(self: *Transaction, io: Io) Error!void {
        const id = @backingInt(meta_page.id);
        assert(self.pages.get(id) == null);
        const view = try self.store.read(io, id, self.base);
        const before = Meta.decode(view.bytes);
        self.store.release(io, view);
        if (std.meta.eql(try before, self.meta)) return;
        const edit = try self.blank(io, id);
        defer self.release_edit(edit);

        self.meta.encode(edit.bytes);
        header.poke_type(edit.bytes, .store_meta);
    }

    /// Takes all changes back and ends the transaction. Nothing may be held. Cannot fail: what is
    /// in the log already counts for nothing.
    pub fn rollback(self: *Transaction, io: Io) void {
        assert(self.state != .done);
        assert(self.state != .started);
        const store = self.store;
        var it = self.pages.valueIterator();
        while (it.next()) |page| {
            if (page.bytes.len > 0) self.drop_bytes(page);
        }
        assert(self.resident == 0);
        self.pages.deinit(store.gpa);
        if (self.state != .lost) { // That one has no turn any more.
            self.points.deinit(store.gpa);
            store.end_turn(io);
        }
        self.state = .done;
    }

    /// Remembers the state as it is now and returns the number of the savepoint, one more than the
    /// last one that is still there; the first is 1.
    pub fn savepoint_begin(self: *Transaction) Error!u32 {
        assert(self.state == .open);
        const level = try self.points.begin(self.store.gpa, self.meta);
        assert(level >= 1);
        return level;
    }

    /// Back to the state of savepoint `level`, which stays; later ones are gone. Nothing may be
    /// held.
    pub fn savepoint_rollback(self: *Transaction, io: Io, level: u32) Error!void {
        assert(self.state == .open);
        assert(level >= 1);
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);

        // Half-way back is no state that anybody wants to commit.
        errdefer self.state = .failed;
        try self.points.rollback(self, io, level);
    }

    /// Forgets savepoint `level` and later ones; the changes since stay.
    pub fn savepoint_release(self: *Transaction, level: u32) void {
        assert(self.state == .open);
        assert(level >= 1);
        self.points.release(self, level);
    }
};

fn id_less(_: void, a: Image, b: Image) bool {
    assert(a.id >= 1);
    assert(b.id >= 1);
    return a.id < b.id;
}

test {
    _ = @import("transaction_test.zig"); // Contract tests live in their own files.
}
