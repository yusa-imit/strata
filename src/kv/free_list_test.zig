//! Tests for `free_list.zig` through `Db.open`: a torn free list is rebuilt from the tree with
//! nothing lost, pages leaked before come back with it, and with a damaged tree nothing is
//! guessed: reads go on and writes that need a page are `Corrupted`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const header = @import("../page/header.zig");
const manager = @import("../page/manager.zig");
const node = @import("../btree/node.zig");
const fx = @import("db_fixtures.zig");

const Db = fx.Db;
const Id = header.Id;
const io = testing.io;
const gpa = testing.allocator;
const count: u32 = 60;

fn open(tmp: *testing.TmpDir, options: fx.Options) !Db {
    assert(options.page_size >= 512);
    assert(options.sync_policy == .none);
    return Db.open(io, gpa, tmp.dir, fx.sub_path, options);
}

/// `count` keys, the odd ones deleted again and checkpointed: a free list of many pages.
fn prepare(tmp: *testing.TmpDir, options: fx.Options, scratch: []u8) !u32 {
    assert(scratch.len == options.value_len_max);
    assert(count >= 2);
    var db = try open(tmp, options);
    defer db.close();

    try testing.expectEqual(.sound, db.free_list_state());
    try fx.fill(&db, scratch, options.value_len_max, count, 1);
    try fx.delete_odd(&db, count);
    try db.checkpoint();
    assert(db.state.pm.freelist_head != null);
    return db.state.pm.page_count;
}

/// Overwrites one page of the page file through a manager, `bytes` as they are.
fn write_page(tmp: *testing.TmpDir, options: fx.Options, id: ?Id, bytes: []const u8) !void {
    assert(bytes.len == options.page_size);
    var sub = try tmp.dir.openDir(io, fx.sub_path, .{});
    defer sub.close(io);
    var pm: manager.PageManager = undefined;
    try manager.PageManager.open(&pm, io, sub, "pages.db", .{
        .page_size = options.page_size,
        .page_count_max = options.page_count_max,
        .sync_policy = .none,
    });
    defer pm.close(io);

    const target = id orelse pm.freelist_head.?;
    assert(@backingInt(target) < pm.page_count);
    try pm.file.writeAtAll(io, bytes, @as(u64, options.page_size) * @backingInt(target));
}

/// Ids on the free list, by popping them all; the database is closed without a write after.
fn drain(db: *Db) !u32 {
    const pm = &db.state.pm;
    assert(!pm.freelist_damaged);
    var popped: u32 = 0;
    for (0..pm.page_count) |_| {
        if (pm.freelist_head == null) break;
        _ = try pm.allocate(io);
        popped += 1;
    }
    assert(pm.freelist_head == null);
    return popped;
}

test "free list: a torn head trunk is rebuilt, nothing is lost and no page is leaked" {
    for ([_]u32{ 512, 4096 }) |page_size| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const options = fx.options(page_size, .none);
        const scratch = try gpa.alloc(u8, options.value_len_max);
        defer gpa.free(scratch);
        const page_count = try prepare(&tmp, options, scratch);
        const zeros = try gpa.alloc(u8, page_size);
        defer gpa.free(zeros);

        @memset(zeros, 0);
        try write_page(&tmp, options, null, zeros);
        {
            var db = try open(&tmp, options);
            defer db.close();
            try testing.expectEqual(.rebuilt, db.free_list_state());
            try fx.check(&db, scratch, options.value_len_max, count, 1, false);
            // What was deleted fits in what is free again: the file does not grow.
            var key_buf: [8]u8 = undefined;
            const value = fx.value_of(scratch, options.value_len_max, 1, 1);
            try db.put(fx.key_of(&key_buf, 1), value);
            try testing.expectEqual(page_count, db.state.pm.page_count);
        }
        var db = try open(&tmp, options); // Rebuilt once: sound from here on.
        defer db.close();
        try testing.expectEqual(.sound, db.free_list_state());
        try db.state.tree.validate(io, gpa);
    }
}

test "free list: a rebuild brings back pages that an earlier crash leaked" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const options = fx.options(512, .none);
    const scratch = try gpa.alloc(u8, options.value_len_max);
    defer gpa.free(scratch);
    _ = try prepare(&tmp, options, scratch);

    var free_before: u32 = 0;
    {
        var db = try open(&tmp, options);
        defer db.close();
        free_before = try drain(&db); // Popped and used by nobody: leaked, list empty.
    }
    { // A head that is no trunk: page 0 names a page of the tree.
        var sub = try tmp.dir.openDir(io, fx.sub_path, .{});
        defer sub.close(io);
        var pm: manager.PageManager = undefined;
        try manager.PageManager.open(&pm, io, sub, "pages.db", .{
            .page_size = 512,
            .page_count_max = options.page_count_max,
            .sync_policy = .none,
        });
        defer pm.close(io);
        try testing.expectEqual(@as(?Id, null), pm.freelist_head);
        try pm.replace_freelist(io, @fromBackingInt(1)); // The root.
    }
    var db = try open(&tmp, options);
    defer db.close();
    try testing.expectEqual(.rebuilt, db.free_list_state());
    try fx.check(&db, scratch, options.value_len_max, count, 1, false);
    try testing.expectEqual(free_before, try drain(&db));
}

test "free list: with a damaged tree reads go on and no page is handed out" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const options = fx.options(512, .none);
    const scratch = try gpa.alloc(u8, options.value_len_max);
    defer gpa.free(scratch);
    _ = try prepare(&tmp, options, scratch);

    const leaf = leaf: { // The first leaf: the one that holds key 0.
        var db = try open(&tmp, options);
        defer db.close();
        break :leaf try leaf_of(&db, 0);
    };
    const zeros: [512]u8 = @splat(0);
    try write_page(&tmp, options, null, &zeros);
    try write_page(&tmp, options, leaf, &zeros);

    var db = try open(&tmp, options);
    defer db.close();
    try testing.expectEqual(.unusable, db.free_list_state());
    var key_buf: [8]u8 = undefined;
    const last = fx.key_of(&key_buf, count - 2);
    const want = fx.value_of(scratch, options.value_len_max, count - 2, 1);
    try testing.expectEqualSlices(u8, want, (try db.get(last)).?);
    const long = try gpa.alloc(u8, options.value_len_max);
    defer gpa.free(long);

    @memset(long, 'x');
    try testing.expectError(error.Corrupted, db.put(last, long)); // Needs an overflow chain.
}

/// The leaf that holds key `n`, by walking down from the root.
fn leaf_of(db: *Db, n: u32) !Id {
    const internal = @import("../btree/internal.zig");
    assert(n < count);
    assert(db.state.tree.root != .file_header);
    var key_buf: [8]u8 = undefined;
    const key = fx.key_of(&key_buf, n);
    var id = db.state.tree.root;
    for (0..node.height_limit) |_| {
        var guard = try db.state.pool.fetch(io, id);
        defer guard.release();
        const page = guard.bytes();
        if (header.peek(page).page_type == .btree_leaf) return id;
        const view = try internal.parse_internal(page, page[node.offset_level]);
        var index: u16 = 0;
        for (0..view.count) |i| {
            if (std.mem.order(u8, key, (try view.entry(@intCast(i))).key) == .lt) break;
            index += 1;
        }
        id = try view.child_at(index);
    }
    return error.TestUnexpectedResult;
}
