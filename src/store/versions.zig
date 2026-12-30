//! Which versions of which pages the log holds (ADR-0006 section 4). A commit adds a version of
//! each page it changed; a version goes when no reader can see it any more, or when the page file
//! has it. A page without an entry is as the page file has it.
//!
//! Invariants: the versions of a page form a list from the newest to the oldest, strictly
//! descending by the LSN of their commit; `newest` holds the index of the first one and no page
//! without any.
//! Allocation: two arrays that grow with the number of pages changed since they last were written
//! to the page file, from the `gpa` of each call. `reserve` does it ahead, so that a commit whose
//! frames are in the log cannot fail for lack of memory.
//! Thread-safety: none; the lock of its shard guards it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const frame = @import("../wal/frame.zig");
const Snapshots = @import("snapshots.zig").Snapshots;

const Lsn = frame.Lsn;
const none: u32 = std.math.maxInt(u32);
const Node = struct { lsn: Lsn, at: Lsn, older: u32 };

/// A version of a page: the commit that wrote it, and where in the log its image is.
pub const Version = struct { lsn: Lsn, at: Lsn };

pub const Versions = struct {
    newest: std.AutoHashMapUnmanaged(u32, u32),
    nodes: std.ArrayList(Node),
    /// Head of the list of unused nodes, linked by `older`.
    unused: u32,
    /// Versions in use, of all pages.
    count: u32,

    pub const empty: Versions = .{
        .newest = .empty,
        .nodes = .empty,
        .unused = none,
        .count = 0,
    };

    pub fn deinit(self: *Versions, gpa: Allocator) void {
        assert(self.count <= self.nodes.items.len);
        assert(self.newest.count() <= self.count);
        self.newest.deinit(gpa);
        self.nodes.deinit(gpa);
        self.* = undefined;
    }

    /// Makes room for `more` calls of `add`.
    pub fn reserve(self: *Versions, gpa: Allocator, more: u32) Allocator.Error!void {
        assert(more <= none - self.nodes.items.len);
        try self.newest.ensureUnusedCapacity(gpa, more);
        try self.nodes.ensureUnusedCapacity(gpa, more);
        assert(self.nodes.unusedCapacitySlice().len >= more);
    }

    /// The version of page `id` that a reader at commit `upto` sees, or null for the page file's.
    pub fn find(self: *const Versions, id: u32, upto: Lsn) ?Version {
        assert(upto < frame.lsn_limit);
        var index = self.newest.get(id) orelse return null;
        for (0..self.count) |_| {
            const node = self.nodes.items[index];
            if (node.lsn <= upto) return .{ .lsn = node.lsn, .at = node.at };
            if (node.older == none) return null;
            assert(self.nodes.items[node.older].lsn < node.lsn);
            index = node.older;
        }
        unreachable; // Proof: a list has at most `count` nodes and each pass goes one further.
    }

    /// Commit `lsn` changed page `id`; its image is at `at`. `reserve` made room for it.
    pub fn add(self: *Versions, id: u32, lsn: Lsn, at: Lsn) void {
        assert(at < lsn);
        const entry = self.newest.getOrPutAssumeCapacity(id);
        const older = if (entry.found_existing) entry.value_ptr.* else none;
        if (older != none) assert(self.nodes.items[older].lsn < lsn);
        const node: Node = .{ .lsn = lsn, .at = at, .older = older };
        if (self.unused != none) {
            entry.value_ptr.* = self.unused;
            self.unused = self.nodes.items[self.unused].older;
            self.nodes.items[entry.value_ptr.*] = node;
        } else {
            entry.value_ptr.* = @intCast(self.nodes.items.len);
            self.nodes.appendAssumeCapacity(node);
        }
        self.count += 1;
    }

    /// Takes away one version of page `id` that no reader sees, and that none can see from now on,
    /// and returns its commit; null when there is none. The newest one always stays, because the
    /// next transaction builds on it.
    pub fn take_unseen(self: *Versions, id: u32, snapshots: *const Snapshots) ?Lsn {
        var newer = self.newest.get(id) orelse return null;
        for (0..self.count) |_| {
            const index = self.nodes.items[newer].older;
            if (index == none) return null;
            const node = self.nodes.items[index];
            assert(node.lsn < self.nodes.items[newer].lsn);
            if (!snapshots.any_in(node.lsn, self.nodes.items[newer].lsn)) {
                self.nodes.items[newer].older = node.older;
                self.discard(index);
                return node.lsn;
            }
            newer = index;
        }
        unreachable; // Proof: as in `find`.
    }

    /// Takes away the newest version of page `id` if its commit is after `lsn`, and returns that
    /// commit, which has not come to be.
    pub fn take_lost(self: *Versions, id: u32, lsn: Lsn) ?Lsn {
        const newest = self.newest.getPtr(id) orelse return null;
        const index = newest.*;
        const node = self.nodes.items[index];
        assert(node.lsn >= 1);
        if (node.lsn <= lsn) return null;
        if (node.older == none) assert(self.newest.remove(id)) else newest.* = node.older;
        self.discard(index);
        return node.lsn;
    }

    /// The oldest version of page `id`, or null when the page file's is the only one.
    pub fn oldest(self: *const Versions, id: u32) ?Version {
        var index = self.newest.get(id) orelse return null;
        assert(self.count >= 1);
        for (0..self.count) |_| {
            const node = self.nodes.items[index];
            assert(node.lsn >= 1); // Not one from the list of unused ones.
            if (node.older == none) return .{ .lsn = node.lsn, .at = node.at };
            index = node.older;
        }
        unreachable; // Proof: as in `find`.
    }

    /// Takes away the oldest version of page `id`: the page file has it now.
    pub fn take_oldest(self: *Versions, id: u32) void {
        var index = self.newest.get(id).?;
        assert(self.count >= 1);
        if (self.nodes.items[index].older == none) {
            assert(self.newest.remove(id));
            return self.discard(index);
        }
        for (0..self.count) |_| {
            const older = self.nodes.items[index].older;
            assert(older != none);
            if (self.nodes.items[older].older == none) {
                self.nodes.items[index].older = none;
                return self.discard(older);
            }
            index = older;
        }
        unreachable; // Proof: as in `find`.
    }

    fn discard(self: *Versions, index: u32) void {
        assert(index < self.nodes.items.len);
        assert(self.count >= 1);
        self.nodes.items[index] = .{ .lsn = 0, .at = 0, .older = self.unused };
        self.unused = index;
        self.count -= 1;
    }
};

test "a reader sees the version of its own commit, and unseen ones go" {
    const gpa = std.testing.allocator;
    var snapshots: Snapshots = .empty;
    defer snapshots.deinit(gpa);
    var versions: Versions = .empty;
    defer versions.deinit(gpa);

    try versions.reserve(gpa, 4);
    try snapshots.begin(gpa, 5);
    versions.add(7, 10, 9);
    versions.add(7, 20, 19);
    try snapshots.begin(gpa, 20);
    versions.add(7, 30, 29);
    versions.add(7, 40, 39);
    snapshots.advance(40);
    try std.testing.expectEqual(null, versions.find(7, 5));
    try std.testing.expectEqual(null, versions.find(8, 40));
    try std.testing.expectEqual(19, versions.find(7, 20).?.at);
    try std.testing.expectEqual(29, versions.find(7, 39).?.at);
    try std.testing.expectEqual(39, versions.find(7, 1000).?.at);

    // 30 lies between two commits nobody reads at; 10 as well, for the reader at 5 is before it.
    try std.testing.expectEqual(30, versions.take_unseen(7, &snapshots).?);
    try std.testing.expectEqual(10, versions.take_unseen(7, &snapshots).?);
    try std.testing.expectEqual(null, versions.take_unseen(7, &snapshots));
    try std.testing.expectEqual(2, versions.count);

    snapshots.end(5);
    try std.testing.expectEqual(20, versions.oldest(7).?.lsn);
    versions.take_oldest(7);
    try std.testing.expectEqual(40, versions.oldest(7).?.lsn);
    versions.take_oldest(7);
    try std.testing.expectEqual(null, versions.oldest(7));
    try std.testing.expectEqual(0, versions.count);
    snapshots.end(20);
}

test "versions of commits that may still be lost: none before them goes, and they can" {
    const gpa = std.testing.allocator;
    var snapshots: Snapshots = .empty;
    defer snapshots.deinit(gpa);
    var versions: Versions = .empty;
    defer versions.deinit(gpa);

    try versions.reserve(gpa, 5);
    versions.add(7, 10, 9);
    snapshots.advance(10);
    versions.add(7, 20, 19);
    versions.add(7, 30, 29);
    versions.add(8, 30, 28);
    // The next reader may begin at 10, 20 or 30.
    try std.testing.expectEqual(null, versions.take_unseen(7, &snapshots));
    snapshots.advance(20);
    try std.testing.expectEqual(10, versions.take_unseen(7, &snapshots).?);
    try std.testing.expectEqual(null, versions.take_unseen(7, &snapshots));

    try std.testing.expectEqual(30, versions.take_lost(7, 20).?);
    try std.testing.expectEqual(null, versions.take_lost(7, 20));
    try std.testing.expectEqual(30, versions.take_lost(8, 20).?);
    try std.testing.expectEqual(null, versions.take_lost(8, 20));
    try std.testing.expectEqual(19, versions.find(7, 40).?.at);
    try std.testing.expectEqual(null, versions.find(8, 40));
    try std.testing.expectEqual(1, versions.count);
}
