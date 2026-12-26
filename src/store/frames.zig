//! The page cache of a store (ADR-0006 section 5): page versions in memory, found by page id and
//! the LSN of the commit that wrote the version, 0 for the version that is in the page file.
//!
//! Every page here is committed and never changes, so any number of readers share a frame, and any
//! frame that nobody has pinned may go: the log or the page file has the bytes. The pages that a
//! transaction is changing are not here but in the transaction (`transaction.zig`).
//!
//! Invariants: `map` names exactly the slots that are not `unused`; a `loading` slot is pinned by
//! the one who reads the bytes; `held` counts the slots with bytes. `held` exceeds `count_max` only
//! while so many are pinned: rather than to fail a reader, the cache grows, and shrinks at `unpin`.
//! A store in memory has no other place for a page, so its `count_max` has no limit and nothing is
//! ever evicted.
//! Allocation: page buffers one by one, and the two tables, from the `gpa` of each call.
//! Thread-safety: none; the lock of its shard guards it. The bytes of a pinned frame may be read
//! without it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const header = @import("../page/header.zig");
const frame = @import("../wal/frame.zig");

const Lsn = frame.Lsn;
const none: u32 = std.math.maxInt(u32);

pub const Key = struct { id: u32, lsn: Lsn };
const State = enum { unused, loading, ready };

const Slot = struct {
    key: Key,
    /// `page_size` bytes; empty in an unused slot.
    bytes: []u8,
    pins: u32,
    state: State,
    /// Used since the clock hand last passed.
    referenced: bool,
    next_unused: u32,
};

pub const Frames = struct {
    slots: std.ArrayList(Slot),
    map: std.AutoHashMapUnmanaged(Key, u32),
    /// Head of the list of unused slots.
    unused: u32,
    held: u32,
    hand: u32,
    count_max: u32,
    page_size: u32,
    /// Calls of `adopt` still to come for which there must be room, whoever claims slots before.
    reserved: u32,

    pub fn init(page_size: u32, count_max: u32) Frames {
        assert(header.page_size_valid(page_size));
        assert(count_max >= 1);
        return .{
            .slots = .empty,
            .map = .empty,
            .unused = none,
            .held = 0,
            .hand = 0,
            .count_max = count_max,
            .page_size = page_size,
            .reserved = 0,
        };
    }

    pub fn deinit(self: *Frames, gpa: Allocator) void {
        assert(self.held == self.map.count());
        for (self.slots.items) |slot| {
            assert(slot.pins == 0);
            gpa.free(slot.bytes);
        }
        self.slots.deinit(gpa);
        self.map.deinit(gpa);
        self.* = undefined;
    }

    /// The slot of `key`, `loading` or `ready`, or null.
    pub fn find(self: *const Frames, key: Key) ?u32 {
        assert(self.held == self.map.count());
        const index = self.map.get(key) orelse return null;
        assert(self.slots.items[index].state != .unused);
        return index;
    }

    pub fn is_ready(self: *const Frames, index: u32) bool {
        assert(self.slots.items[index].state != .unused);
        assert(self.slots.items[index].bytes.len == self.page_size);
        return self.slots.items[index].state == .ready;
    }

    pub fn bytes_of(self: *const Frames, index: u32) []u8 {
        assert(self.slots.items[index].pins >= 1);
        assert(self.slots.items[index].state != .unused);
        return self.slots.items[index].bytes;
    }

    pub fn pin(self: *Frames, index: u32) void {
        const slot = &self.slots.items[index];
        assert(slot.state == .ready);
        assert(slot.pins < std.math.maxInt(u32));
        slot.pins += 1;
        slot.referenced = true;
    }

    pub fn unpin(self: *Frames, gpa: Allocator, index: u32) void {
        const slot = &self.slots.items[index];
        assert(slot.pins >= 1);
        assert(slot.state == .ready);
        slot.pins -= 1;
        if (slot.pins == 0 and self.held > self.count_max) self.discard(gpa, index);
    }

    /// Makes room for `more` calls of `adopt`, which then cannot fail, and takes the place of an
    /// earlier call that came to nothing.
    pub fn reserve(self: *Frames, gpa: Allocator, more: u32) Allocator.Error!void {
        self.reserved = 0;
        try self.make_room(gpa, more);
        self.reserved = more;
    }

    fn make_room(self: *Frames, gpa: Allocator, more: u32) Allocator.Error!void {
        assert(more <= none - self.slots.items.len);
        try self.slots.ensureUnusedCapacity(gpa, more);
        try self.map.ensureUnusedCapacity(gpa, more);
        assert(self.slots.unusedCapacitySlice().len >= more);
    }

    /// A pinned slot for `key`, which has none yet, with bytes for the caller to fill: `loading`
    /// until `ready` or `abandon`.
    pub fn claim(self: *Frames, gpa: Allocator, key: Key) Allocator.Error!u32 {
        assert(self.map.get(key) == null);
        try self.make_room(gpa, self.reserved + 1);
        const bytes = self.evict() orelse try gpa.alloc(u8, self.page_size);
        const index = self.put(key, bytes);
        const slot = &self.slots.items[index];
        slot.state = .loading;
        slot.pins = 1;
        assert(slot.bytes.len == self.page_size);
        return index;
    }

    /// The bytes of a claimed slot are there.
    pub fn ready(self: *Frames, index: u32) void {
        const slot = &self.slots.items[index];
        assert(slot.state == .loading);
        assert(slot.pins == 1);
        slot.state = .ready;
    }

    /// The bytes of a claimed slot could not be read.
    pub fn abandon(self: *Frames, gpa: Allocator, index: u32) void {
        const slot = &self.slots.items[index];
        assert(slot.state == .loading);
        assert(slot.pins == 1);
        slot.pins = 0;
        self.discard(gpa, index);
    }

    /// Takes over `bytes`, a page that a commit has written as `key`. `reserve` made room for it.
    pub fn adopt(self: *Frames, gpa: Allocator, key: Key, bytes: []u8) void {
        assert(bytes.len == self.page_size);
        assert(self.map.get(key) == null);
        assert(self.reserved >= 1);
        self.reserved -= 1;
        if (self.evict()) |old| gpa.free(old);
        const index = self.put(key, bytes);
        assert(self.slots.items[index].state == .ready);
    }

    /// Forgets the version `key`, if it is here. Nobody may have it pinned.
    pub fn drop(self: *Frames, gpa: Allocator, key: Key) void {
        const index = self.map.get(key) orelse return;
        assert(self.slots.items[index].pins == 0);
        assert(self.slots.items[index].state == .ready);
        self.discard(gpa, index);
    }

    /// The version `from` is now called `to`, which must not be here: the page file has it.
    pub fn rename(self: *Frames, from: Key, to: Key) void {
        assert(from.id == to.id);
        assert(self.map.get(to) == null);
        const index = self.map.get(from) orelse return;
        assert(self.map.remove(from));
        self.map.putAssumeCapacityNoClobber(to, index); // The removal made room.
        self.slots.items[index].key = to;
    }

    /// A slot that holds `bytes` as `key`, `ready` and not pinned. Room was reserved.
    fn put(self: *Frames, key: Key, bytes: []u8) u32 {
        assert(bytes.len == self.page_size);
        const slot: Slot = .{
            .key = key,
            .bytes = bytes,
            .pins = 0,
            .state = .ready,
            .referenced = true,
            .next_unused = none,
        };
        const index = if (self.unused == none) appended: {
            self.slots.appendAssumeCapacity(slot);
            break :appended @as(u32, @intCast(self.slots.items.len - 1));
        } else self.unused;
        if (index == self.unused) {
            self.unused = self.slots.items[index].next_unused;
            self.slots.items[index] = slot;
        }
        self.map.putAssumeCapacityNoClobber(key, index);
        self.held += 1;
        assert(self.held == self.map.count());
        return index;
    }

    /// Frees the bytes of a slot that nobody has pinned.
    fn discard(self: *Frames, gpa: Allocator, index: u32) void {
        const bytes = self.slots.items[index].bytes;
        self.vacate(index);
        assert(bytes.len == self.page_size);
        gpa.free(bytes);
    }

    fn vacate(self: *Frames, index: u32) void {
        const slot = &self.slots.items[index];
        assert(slot.pins == 0);
        assert(slot.state != .unused);
        assert(self.map.remove(slot.key));
        slot.* = .{
            .key = .{ .id = 0, .lsn = 0 },
            .bytes = &.{},
            .pins = 0,
            .state = .unused,
            .referenced = false,
            .next_unused = self.unused,
        };
        self.unused = index;
        self.held -= 1;
    }

    /// When the cache is full, the bytes of a page that has not been used for a while, which are
    /// the caller's from now on; null when it is not full, or when every page is pinned.
    fn evict(self: *Frames) ?[]u8 {
        if (self.held < self.count_max) return null;
        const count: u32 = @intCast(self.slots.items.len);
        assert(self.held <= count);
        for (0..2 * @as(u64, count)) |_| { // Once to clear the marks, once more to find one.
            const index = self.hand;
            self.hand = if (index + 1 < count) index + 1 else 0;
            assert(index < count);
            const slot = &self.slots.items[index];
            if (slot.state != .ready or slot.pins > 0) continue;
            if (slot.referenced) {
                slot.referenced = false;
                continue;
            }
            const bytes = slot.bytes;
            self.vacate(index);
            return bytes;
        }
        return null;
    }
};

test "a full cache evicts what nobody has pinned, and grows rather than to fail" {
    const gpa = std.testing.allocator;
    var frames: Frames = .init(512, 2);
    defer frames.deinit(gpa);

    const a = try frames.claim(gpa, .{ .id = 1, .lsn = 0 });
    try std.testing.expect(!frames.is_ready(a));
    frames.ready(a);
    const b = try frames.claim(gpa, .{ .id = 2, .lsn = 0 });
    frames.ready(b);
    const c = try frames.claim(gpa, .{ .id = 2, .lsn = 9 }); // Both are pinned.
    frames.ready(c);
    try std.testing.expectEqual(3, frames.held);
    frames.unpin(gpa, b);
    try std.testing.expectEqual(2, frames.held);
    try std.testing.expectEqual(null, frames.find(.{ .id = 2, .lsn = 0 }));

    frames.rename(.{ .id = 2, .lsn = 9 }, .{ .id = 2, .lsn = 0 });
    try std.testing.expectEqual(c, frames.find(.{ .id = 2, .lsn = 0 }).?);
    frames.unpin(gpa, c);
    const d = try frames.claim(gpa, .{ .id = 3, .lsn = 0 }); // Takes the place of `c`.
    try std.testing.expectEqual(2, frames.held);
    try std.testing.expectEqual(null, frames.find(.{ .id = 2, .lsn = 0 }));
    frames.abandon(gpa, d);
    try std.testing.expectEqual(null, frames.find(.{ .id = 3, .lsn = 0 }));

    try frames.reserve(gpa, 1);
    frames.adopt(gpa, .{ .id = 4, .lsn = 0 }, try gpa.alloc(u8, 512));
    frames.drop(gpa, .{ .id = 4, .lsn = 0 });
    frames.unpin(gpa, a);
    try std.testing.expectEqual(1, frames.held);
}

test "room that a commit has reserved is not given to readers" {
    const gpa = std.testing.allocator;
    var frames: Frames = .init(512, 1000);
    defer frames.deinit(gpa);

    try frames.reserve(gpa, 3);
    for (1..200) |id| { // While the commit waits for its sync.
        const slot = try frames.claim(gpa, .{ .id = @intCast(id), .lsn = 0 });
        frames.ready(slot);
        frames.unpin(gpa, slot);
    }
    for (0..3) |_| {
        try std.testing.expect(frames.slots.unusedCapacitySlice().len >= frames.reserved);
        const id: u32 = 1000 + frames.reserved;
        frames.adopt(gpa, .{ .id = id, .lsn = 9 }, try gpa.alloc(u8, 512));
    }
    try std.testing.expectEqual(0, frames.reserved);
    try std.testing.expectEqual(202, frames.held);
}
