//! The free list of a database that was just opened: used as it stands, or rebuilt from the
//! tree when a power cut left it torn (ADR-0005 section 4 step 9, ADR-0002 section 7).
//!
//! `settle` runs after redo and before the first write. The usual open costs one read per trunk
//! page. A torn list costs a full read of the tree, which is also a full validation of it: only
//! a tree that is sound can say which pages are free. When the tree is damaged too, nothing can,
//! so the list is left alone and marked unusable: reads go on, and a write that needs a page is
//! `Corrupted`, because any page handed out could be one that is in use.
//!
//! Allocation: one bitmap of one bit per page, from `gpa`, freed before `settle` returns, and
//! none when the list is empty. `io` is passed per call.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const buffer_pool = @import("../cache/buffer_pool.zig");
const freelist_repair = @import("../page/freelist_repair.zig");
const header = @import("../page/header.zig");
const validate = @import("../btree/validate.zig");
const errors = @import("errors.zig");

/// What `Db.open` made of the free list.
pub const State = enum {
    /// Used as it was on disk.
    sound,
    /// Torn, and written anew from the pages the tree does not reach.
    rebuilt,
    /// Torn, and so is the tree: no page can be handed out or taken back.
    unusable,
};

/// Checks the free list of the page file behind `pool` and rebuilds it if needed. `commit_lsn`
/// is the last commit point. Preconditions: redo has run, nothing in the pool is dirty or
/// pinned, and page 0 names every page of the file.
pub fn settle(
    io: Io,
    gpa: Allocator,
    pool: *buffer_pool.BufferPool,
    root: header.Id,
    commit_lsn: u64,
) errors.Error!State {
    const pm = pool.pages;
    assert(pool.dirty_count == 0);
    assert(pool.pinned_count() == 0);
    assert(pm.count_published == pm.page_count);
    if (pm.freelist_head == null) return .sound;
    const bits = try gpa.alloc(u8, freelist_repair.bitmap_len(pm.page_count));
    defer gpa.free(bits);

    @memset(bits, 0);
    if (!freelist_repair.mark(bits, pm.page_count, root)) return error.Corrupted;
    const verdict = freelist_repair.check(pm, io, bits) catch |err| return errors.map(err);
    if (verdict == .sound) return .sound;

    @memset(bits, 0);
    validate.run(pool, io, root, bits) catch |err| switch (errors.map(err)) {
        error.Corrupted, error.ChecksumMismatch => {
            pm.freelist_damaged = true;
            return .unusable;
        },
        else => |other| return other, // An I/O failure says nothing about the tree.
    };
    _ = freelist_repair.rebuild(pm, io, bits, commit_lsn) catch |err| return errors.map(err);
    assert(pool.pinned_count() == 0);
    return .rebuilt;
}

test {
    _ = @import("free_list_test.zig"); // Contract tests live in their own file.
}
