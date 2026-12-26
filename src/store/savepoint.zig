//! Going back to a point inside a transaction (ADR-0006 section 6). While a savepoint is there, the
//! first change of a page after it keeps what the page was before; going back puts that in place
//! again, newest first.
//!
//! Invariants: savepoints are numbered from 1 without a gap, `marks.items[n - 1]` is number `n`.
//! `undo` is in the order of the changes, so its levels never fall. A changed page carries the
//! level under which its present content began (`Page.level`), at most the current one; a page
//! whose level is lower has not been changed since the current savepoint, so its next change keeps
//! a copy.
//! Allocation: one page buffer for each page that is changed again after a savepoint, unless the
//! log has that content already; from the store's `gpa`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const header = @import("../page/header.zig");
const frame = @import("../wal/frame.zig");
const errors = @import("errors.zig");
const Meta = @import("meta.zig").Meta;
const store_mod = @import("store.zig");
const transaction = @import("transaction.zig");

const Lsn = frame.Lsn;
const Error = errors.Error;
const Page = transaction.Page;
const Transaction = transaction.Transaction;

/// What a page was before its first change under a savepoint.
const Before = union(enum) {
    /// As the last commit has it: the transaction had not changed it.
    committed,
    /// These bytes, which are ours.
    bytes: []u8,
    /// The image this transaction put into the log at this LSN.
    logged: Lsn,
};

const Undo = struct { id: u32, level: u32, level_before: u32, before: Before };

pub const Points = struct {
    marks: std.ArrayList(Meta),
    undo: std.ArrayList(Undo),

    pub const empty: Points = .{ .marks = .empty, .undo = .empty };

    pub fn deinit(self: *Points, gpa: Allocator) void {
        assert(self.marks.items.len <= std.math.maxInt(u32));
        for (self.undo.items) |entry| discard(gpa, entry);
        self.undo.deinit(gpa);
        self.marks.deinit(gpa);
        self.* = undefined;
    }

    /// The number of the last savepoint, 0 when there is none.
    pub fn level(self: *const Points) u32 {
        assert(self.marks.items.len <= std.math.maxInt(u32));
        assert(self.marks.items.len > 0 or self.undo.items.len == 0);
        return @intCast(self.marks.items.len);
    }

    pub fn begin(self: *Points, gpa: Allocator, meta: Meta) Allocator.Error!u32 {
        assert(self.marks.items.len < std.math.maxInt(u32));
        try self.marks.append(gpa, meta);
        assert(self.level() >= 1);
        return self.level();
    }

    /// The transaction is about to change page `id` for the first time.
    pub fn note_new(self: *Points, gpa: Allocator, id: u32) Allocator.Error!void {
        assert(id >= 1);
        const now = self.level();
        if (now == 0) return;
        const entry: Undo = .{ .id = id, .level = now, .level_before = 0, .before = .committed };
        try self.undo.append(gpa, entry);
    }

    /// The transaction is about to change `page`, which it has changed before.
    pub fn before_change(self: *Points, owner: *Transaction, id: u32, page: *Page) Error!void {
        const now = self.level();
        assert(page.level <= now);
        if (page.level == now) return;
        const gpa = owner.store.gpa;
        try self.undo.ensureUnusedCapacity(gpa, 1);
        const before: Before = if (page.dirty)
            .{ .bytes = try gpa.dupe(u8, page.bytes) }
        else
            .{ .logged = page.at };
        if (before == .logged) assert(page.at != 0);
        self.undo.appendAssumeCapacity(.{
            .id = id,
            .level = now,
            .level_before = page.level,
            .before = before,
        });
        page.level = now;
    }

    /// Undoes everything since savepoint `target`, which stays.
    pub fn rollback(self: *Points, owner: *Transaction, io: Io, target: u32) Error!void {
        assert(target >= 1);
        assert(target <= self.level());
        const gpa = owner.store.gpa;
        while (self.undo.items.len > 0) {
            const entry = self.undo.items[self.undo.items.len - 1];
            if (entry.level < target) break;
            try restore(owner, io, entry);
            discard(gpa, entry);
            _ = self.undo.pop();
        }
        owner.meta = self.marks.items[target - 1];
        self.marks.shrinkRetainingCapacity(target);
    }

    /// Forgets savepoint `target` and later ones: their changes now belong to the one before.
    pub fn release(self: *Points, owner: *Transaction, target: u32) void {
        assert(target >= 1);
        assert(target <= self.level());
        const under = target - 1;
        var index = self.undo.items.len;
        while (index > 0) {
            index -= 1;
            const entry = &self.undo.items[index];
            if (entry.level < target) break;
            entry.level = under;
            entry.level_before = @min(entry.level_before, under);
            if (owner.pages.getPtr(entry.id)) |page| page.level = @min(page.level, under);
        }
        self.marks.shrinkRetainingCapacity(under);
        if (under > 0) return;
        assert(index == 0); // Every change was under a savepoint.
        for (self.undo.items) |entry| discard(owner.store.gpa, entry); // Nobody can go back.
        self.undo.clearRetainingCapacity();
    }
};

fn discard(gpa: Allocator, entry: Undo) void {
    assert(entry.id >= 1);
    assert(entry.level_before <= entry.level);
    if (entry.before == .bytes) gpa.free(entry.before.bytes);
}

/// Gives a page the content it had before `entry`.
fn restore(owner: *Transaction, io: Io, entry: Undo) Error!void {
    const page = owner.pages.getPtr(entry.id).?;
    assert(page.pins == 0);
    assert(page.level >= entry.level_before);
    if (entry.before == .committed and page.at == 0) {
        owner.drop_bytes(page);
        assert(owner.pages.remove(entry.id));
        return;
    }
    if (entry.before == .logged and entry.before.logged == page.at) {
        // Its last image in the log is the one: only the bytes are newer.
        if (page.bytes.len > 0) owner.drop_bytes(page);
        page.dirty = false;
        page.level = entry.level_before;
        return;
    }
    // The log has a newer image of the page, which the commit would take for the last word. So the
    // older content has to go there again.
    if (page.bytes.len == 0) try owner.give_bytes(page);
    switch (entry.before) {
        .bytes => |bytes| @memcpy(page.bytes, bytes),
        .logged => |at| try owner.read_image(io, entry.id, at, page.bytes),
        .committed => try read_committed(owner, io, entry.id, page.bytes),
    }
    page.dirty = true;
    page.level = entry.level_before;
}

/// The content of page `id` in the last commit. One that nobody has ever written was free then, so
/// any content will do, but the log needs one.
fn read_committed(owner: *Transaction, io: Io, id: u32, buf: []u8) Error!void {
    assert(buf.len == owner.store.page_size);
    assert(owner.store.disk != null); // In memory no page is ever in the log.
    if (try owner.store.is_unwritten(io, id)) {
        @memset(buf, 0);
        header.poke_type(buf, @fromBackingInt(store_mod.page_type_min));
        return;
    }
    const view = try owner.store.read(io, id, owner.base);
    defer owner.store.release(io, view);

    @memcpy(buf, view.bytes);
}

test {
    _ = @import("savepoint_test.zig"); // Contract tests live in their own files.
}
