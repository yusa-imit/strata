//! Free list check and rebuild (ADR-0002 section 7), run once when a database opens.
//!
//! The list is derived data: a page is free when the tree does not reach it. It is written in
//! place and not logged, so a power cut may leave any mix of its old and new pages: page 0
//! naming a trunk that never reached the disk, a trunk half written, one id in two trunks.
//! `check` walks the whole list and says whether it can be used as it stands. When it cannot,
//! the owner of the tree marks every page the tree reaches and `rebuild` writes the list anew
//! from the rest. Nothing is guessed and no page is lost: pages leaked by earlier crashes come
//! back too.
//!
//! Why a list that passes `check` never names a live page: every pop is durable before a log
//! frame uses the page (ADR-0004 rule A) and a page is pushed only once the frame that unlinked
//! it is durable (rule B), so every version of every trunk since the last sync names only pages
//! that are free at the last commit point; and after redo every live page holds its own content,
//! so it does not decode as a trunk.
//!
//! Allocation: none; the caller passes the bitmaps, one bit per page. Stack: up to 128 KiB.
//! `io` is passed per call (ADR-0001). Cost: `check` reads each trunk page once; `rebuild`
//! writes one trunk per `trunk_capacity + 1` free pages and syncs up to three times.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const file = @import("../file/file.zig");
const freelist = @import("freelist.zig");
const header = @import("header.zig");
const manager = @import("manager.zig");

const Id = header.Id;
const PageManager = manager.PageManager;

pub const Verdict = enum { sound, damaged };
pub const CheckError = file.ReadError;
pub const RebuildError = file.WriteError || manager.SyncError;

/// Bytes of a bitmap with one bit per page.
pub fn bitmap_len(page_count: u32) usize {
    assert(page_count >= 1);
    const len = @divFloor(@as(usize, page_count) + 7, 8);
    assert(len * 8 >= page_count);
    return len;
}

/// Walks the list from `freelist_head`. `sound` means that every trunk decodes and that every id
/// lies in the file and appears once in the whole list; then allocation needs no further check.
/// `seen` holds `bitmap_len(page_count)` bytes: set the bits of pages that must not be in the
/// list (the root) and leave the rest zero. An I/O error is not a verdict and is returned.
pub fn check(pm: *PageManager, io: Io, seen: []u8) CheckError!Verdict {
    assert(seen.len == bitmap_len(pm.page_count));
    assert(header.page_size_valid(pm.page_size));
    var scratch: [header.page_size_max]u8 = undefined;
    const page = scratch[0..pm.page_size];
    var next = pm.freelist_head;
    for (0..pm.page_count) |_| {
        const id = next orelse return .sound;
        if (!mark(seen, pm.page_count, id)) return .damaged;
        const offset = @as(u64, pm.page_size) * @backingInt(id);
        pm.file.readAtAll(io, page, offset) catch |err| switch (err) {
            error.UnexpectedEof => return .damaged,
            else => |other| return other,
        };
        const trunk = freelist.decode_trunk(page, id) catch return .damaged;
        for (0..trunk.count) |slot| {
            const entry = freelist.trunk_entry(page, @intCast(slot));
            if (!mark(seen, pm.page_count, entry)) return .damaged;
        }
        next = trunk.next;
    }
    return if (next == null) .sound else .damaged;
}

/// Replaces the list with one that names every page whose bit in `used` is clear, page 0 aside;
/// returns how many. `used` must have a bit for every page the tree reaches, taken with no
/// unlogged change pending. `lsn` is the last commit point: redo then skips every older image of
/// a page that is a trunk now (ADR-0004 rule B). The new trunks are durable before page 0 names
/// them. A crash on the way leaves pages that are free either way, so the next open runs `check`
/// again and ends up here again.
pub fn rebuild(pm: *PageManager, io: Io, used: []const u8, lsn: u64) RebuildError!u32 {
    assert(used.len == bitmap_len(pm.page_count));
    assert(lsn >= pm.wal_lsn);
    const capacity = freelist.trunk_capacity(pm.page_size);
    var scratch: [header.page_size_max]u8 = undefined;
    const page = scratch[0..pm.page_size];
    var head: ?Id = null;
    var trunk: ?Id = null;
    var filled: u32 = 0;
    var free: u32 = 0;
    // From the end of the file, so that `allocate` hands out the lowest pages first.
    for (1..pm.page_count) |step| {
        const id: Id = @fromBackingInt(pm.page_count - @as(u32, @intCast(step)));
        if (is_marked(used, id)) continue;
        free += 1;
        if (trunk != null and filled < capacity) {
            freelist.fill_slot(page, filled, id);
            filled += 1;
            continue;
        }
        if (trunk) |full| try write_trunk(pm, io, page, full, lsn);
        freelist.format_trunk(page, id, head, lsn);
        head = id;
        trunk = id;
        filled = 0;
    }
    if (trunk) |last| try write_trunk(pm, io, page, last, lsn);
    try pm.replace_freelist(io, head);
    assert(pm.freelist_head == head);
    assert((free == 0) == (head == null));
    return free;
}

fn write_trunk(pm: *PageManager, io: Io, page: []u8, id: Id, lsn: u64) file.WriteError!void {
    assert(page.len == pm.page_size);
    assert(@backingInt(id) < pm.page_count);
    header.encode(page, id, .{ .page_type = .free_trunk, .lsn = lsn });
    try pm.file.writeAtAll(io, page, @as(u64, pm.page_size) * @backingInt(id));
}

fn is_marked(bits: []const u8, id: Id) bool {
    const raw = @backingInt(id);
    assert(raw >= 1);
    assert(raw < bits.len * 8);
    return bits[@divFloor(raw, 8)] & (@as(u8, 1) << @intCast(raw % 8)) != 0;
}

/// Sets the bit of `id`; false when it is no page of the file or its bit is set already.
pub fn mark(bits: []u8, page_count: u32, id: Id) bool {
    assert(bits.len == bitmap_len(page_count));
    const raw = @backingInt(id);
    if (raw == 0 or raw >= page_count) return false;
    if (is_marked(bits, id)) return false;
    bits[@divFloor(raw, 8)] |= @as(u8, 1) << @intCast(raw % 8);
    assert(is_marked(bits, id));
    return true;
}

test {
    _ = @import("freelist_repair_test.zig"); // Contract tests live in their own file.
}
