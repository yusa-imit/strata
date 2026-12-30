//! The snapshots that are being read (ADR-0006 section 4): how many readers there are at which
//! commit, and at which one the next may begin, so that no page version goes away that one of them
//! may still ask for.
//!
//! Invariants: `list` is strictly ascending by LSN and no count is 0. `next` only moves forward.
//! No reader begins before it, but one may begin after it, at a commit that is not durable yet.
//! Allocation: `list`, from the `gpa` of each call. Bounded by the snapshots that are open at a
//! time.
//! Thread-safety: none; the store's mutex guards it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const frame = @import("../wal/frame.zig");

const Lsn = frame.Lsn;
const Entry = struct { lsn: Lsn, count: u32 };

pub const Snapshots = struct {
    list: std.ArrayList(Entry),
    /// The last commit that everybody may see. Of those after it, each may be the next.
    next: Lsn,

    pub const empty: Snapshots = .{ .list = .empty, .next = 0 };

    pub fn deinit(self: *Snapshots, gpa: Allocator) void {
        assert(self.list.items.len == 0); // Whoever reads must be done.
        assert(self.list.capacity <= std.math.maxInt(u32));
        self.list.deinit(gpa);
        self.* = undefined;
    }

    /// Everybody may see commit `lsn`. Those who wait for their commits may say so in any order.
    pub fn advance(self: *Snapshots, lsn: Lsn) void {
        assert(lsn < frame.lsn_limit);
        self.next = @max(self.next, lsn);
        assert(self.next >= lsn);
    }

    /// One more reader at `lsn`, a commit that is still there.
    pub fn begin(self: *Snapshots, gpa: Allocator, lsn: Lsn) Allocator.Error!void {
        assert(lsn < frame.lsn_limit);
        const index = self.first_from(lsn);
        const items = self.list.items;
        if (index < items.len and items[index].lsn == lsn) {
            items[index].count += 1;
            return;
        }
        try self.list.insert(gpa, index, .{ .lsn = lsn, .count = 1 });
        assert(self.list.items[index].lsn == lsn);
    }

    /// One reader less at `lsn`, where one must have begun.
    pub fn end(self: *Snapshots, lsn: Lsn) void {
        const index = self.first_from(lsn);
        assert(index < self.list.items.len);
        const entry = &self.list.items[index];
        assert(entry.lsn == lsn);
        entry.count -= 1;
        if (entry.count == 0) _ = self.list.orderedRemove(index);
    }

    /// The commit the oldest reader is at, or null when nobody reads.
    pub fn oldest(self: *const Snapshots) ?Lsn {
        const items = self.list.items;
        if (items.len == 0) return null;
        assert(items[0].count >= 1);
        assert(items[0].lsn <= items[items.len - 1].lsn);
        return items[0].lsn;
    }

    /// True when a reader is at a commit in `[from, to)`, or may still begin at one.
    pub fn any_in(self: *const Snapshots, from: Lsn, to: Lsn) bool {
        assert(from < to);
        if (to > self.next) return true;
        const index = self.first_from(from);
        assert(index <= self.list.items.len);
        return index < self.list.items.len and self.list.items[index].lsn < to;
    }

    /// Index of the first entry at `lsn` or later, `list.items.len` if there is none.
    fn first_from(self: *const Snapshots, lsn: Lsn) usize {
        const items = self.list.items;
        var low: usize = 0;
        var high: usize = items.len;
        for (0..64) |_| { // Halves a range of at most `2^64`.
            if (low == high) break;
            const middle = low + @divFloor(high - low, 2);
            if (items[middle].lsn < lsn) low = middle + 1 else high = middle;
        }
        assert(low == high);
        assert(low == items.len or items[low].lsn >= lsn);
        return low;
    }
};

test "readers at three commits, ended in another order" {
    const gpa = std.testing.allocator;
    var snapshots: Snapshots = .empty;
    defer snapshots.deinit(gpa);

    try std.testing.expectEqual(null, snapshots.oldest());
    try snapshots.begin(gpa, 10);
    try snapshots.begin(gpa, 10);
    try snapshots.begin(gpa, 20);
    try snapshots.begin(gpa, 30);
    snapshots.advance(30);
    snapshots.advance(20); // Whoever waited for this one woke up later.
    try std.testing.expectEqual(30, snapshots.next);
    try std.testing.expectEqual(10, snapshots.oldest().?);
    try std.testing.expect(snapshots.any_in(5, 11));
    try std.testing.expect(!snapshots.any_in(11, 20));
    try std.testing.expect(snapshots.any_in(20, 21));
    // Nobody is there yet, but the next reader may be.
    try std.testing.expect(snapshots.any_in(31, 40));
    snapshots.advance(40);
    try std.testing.expect(!snapshots.any_in(31, 40));

    snapshots.end(20);
    try std.testing.expect(!snapshots.any_in(11, 30));
    snapshots.end(10);
    try std.testing.expectEqual(10, snapshots.oldest().?);
    snapshots.end(10);
    try std.testing.expectEqual(30, snapshots.oldest().?);
    try snapshots.begin(gpa, 25); // For the write-back, at the commit of an old reader.
    try std.testing.expect(snapshots.any_in(25, 30));
    try std.testing.expectEqual(25, snapshots.oldest().?);
    snapshots.end(30);
    snapshots.end(25);
    try std.testing.expectEqual(null, snapshots.oldest());
}
