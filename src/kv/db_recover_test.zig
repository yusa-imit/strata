//! Tests for recovery on `kv.Db.open` and `Db.checkpoint` (ADR-0005 sections 4, 7 and 11, item
//! "Recovery on open"). A crash is `fx.crash_copy`: the page file and the log as they are on
//! disk while the `Db` is open and nothing was flushed, which is what a killed process leaves.
//! Covered: replay at three page sizes, replay twice equals replay once, replay starting at the
//! checkpoint (the older segments are gone), a bounded log, a missing or emptied log beside
//! `wal_lsn` 0 and not 0, a crafted wrong-type root, a torn log tail, and no allocation after a
//! recovering `open`, a zeroed page 1, and a flipped byte in a mid-log frame.
//!
//! Deferred to plan item 10 (crash and fault matrix): the "redo ignores the page lsn" mutant.
//! It needs a stale log beside newer pages, but a log older than the page file's `wal_lsn` is
//! `Corrupted` by `redo_start` before any frame is applied, so no consistent crash image of
//! it can be built here; the replay-twice test below covers idempotence from a replayed state.
//! Also deferred: a `wal_lsn` that names no checkpoint frame (needs a crafted page file).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const header = @import("../page/header.zig");
const manager = @import("../page/manager.zig");
const fault_io = @import("../testing/fault_io.zig");
const fx = @import("db_fixtures.zig");

const Db = fx.Db;
const crash_name = "crash";

fn open_named(tmp: *testing.TmpDir, name: []const u8, options: fx.Options) !Db {
    assert(name.len >= 1);
    assert(options.page_size >= 512);
    return Db.open(testing.io, testing.allocator, tmp.dir, name, options);
}

/// The `wal_lsn` of the page file in `<tmp>/<name>`; the database must not be open.
fn wal_lsn_of(tmp: *testing.TmpDir, name: []const u8, options: fx.Options) !u64 {
    assert(name.len >= 1);
    assert(options.page_size >= 512);
    var sub = try tmp.dir.openDir(testing.io, name, .{ .iterate = true });
    defer sub.close(testing.io);

    var pm: manager.PageManager = undefined;
    try manager.PageManager.open(&pm, testing.io, sub, "pages.db", .{
        .page_size = options.page_size,
        .page_count_max = options.page_count_max,
        .sync_policy = .none,
    });
    defer pm.close(testing.io);

    return pm.wal_lsn;
}

fn crash_and_recover(page_size: u32) !void {
    assert(page_size >= 512);
    assert(page_size <= 65536);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = fx.options(page_size, .none);
    const count = fx.key_count(page_size);
    const scratch = try testing.allocator.alloc(u8, options.value_len_max);
    defer testing.allocator.free(scratch);

    var db = try open_named(&tmp, fx.sub_path, options);
    try fx.fill(&db, scratch, options.value_len_max, count, 0);
    try fx.delete_odd(&db, count);
    try fx.crash_copy(tmp.dir, fx.sub_path, crash_name); // No flush: the pages are not on disk.
    db.close();

    try testing.expectEqual(@as(u64, 0), try wal_lsn_of(&tmp, crash_name, options));
    var rec = try open_named(&tmp, crash_name, options);
    try fx.check(&rec, scratch, options.value_len_max, count, 0, false);
    try fx.fill(&rec, scratch, options.value_len_max, count, 1); // The log continues past it.
    rec.close();

    rec = try open_named(&tmp, crash_name, options);
    defer rec.close();

    try fx.check(&rec, scratch, options.value_len_max, count, 1, true);
}

test "recover: a crash without flush replays every put and delete at 512 B" {
    try crash_and_recover(512);
}

test "recover: a crash without flush replays every put and delete at 4 KiB" {
    try crash_and_recover(4096);
}

test "recover: a crash without flush replays every put and delete at 64 KiB" {
    try crash_and_recover(65536);
}

fn replay_twice(page_size: u32) !void {
    assert(page_size >= 512);
    assert(page_size <= 65536);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = fx.options(page_size, .none);
    const count = fx.key_count(page_size);
    assert(count >= 2); // The odd keys are deleted: there must be some.
    const scratch = try testing.allocator.alloc(u8, options.value_len_max);
    defer testing.allocator.free(scratch);

    var db = try open_named(&tmp, fx.sub_path, options);
    try fx.fill(&db, scratch, options.value_len_max, count, 0);
    try fx.delete_odd(&db, count);
    try fx.crash_copy(tmp.dir, fx.sub_path, "once");
    db.close();

    var once = try open_named(&tmp, "once", options); // Replays, then crashes again at once:
    try fx.crash_copy(tmp.dir, "once", "twice"); // `twice` is replayed pages plus the same log.
    once.close();

    var twice = try open_named(&tmp, "twice", options); // Replays the same frames again.
    try fx.check(&twice, scratch, options.value_len_max, count, 0, false);
    twice.close();

    const bytes_once = try fx.pages_bytes(tmp.dir, "once");
    defer testing.allocator.free(bytes_once);

    const bytes_twice = try fx.pages_bytes(tmp.dir, "twice");
    defer testing.allocator.free(bytes_twice);

    try testing.expectEqualSlices(u8, bytes_once, bytes_twice);
    var again = try open_named(&tmp, "once", options); // Clean now: nothing changes.
    again.close();

    const bytes_again = try fx.pages_bytes(tmp.dir, "once");
    defer testing.allocator.free(bytes_again);

    try testing.expectEqualSlices(u8, bytes_once, bytes_again);
}

test "recover: replaying twice equals replaying once at 512 B" {
    try replay_twice(512);
}

test "recover: replaying twice equals replaying once at 4 KiB" {
    try replay_twice(4096);
}

test "recover: replaying twice equals replaying once at 64 KiB" {
    try replay_twice(65536);
}

fn small_log_options() fx.Options {
    var options = fx.options(512, .none);
    options.wal_segments_max = 8;
    options.wal_segment_bytes_max = 64 * 1024;
    assert(options.wal_segments_max >= 2);
    return options;
}

test "recover: after a checkpoint replay starts at it and the older segments are gone" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = small_log_options();
    const scratch = try testing.allocator.alloc(u8, options.value_len_max);
    defer testing.allocator.free(scratch);

    var db = try open_named(&tmp, fx.sub_path, options);
    try fx.fill(&db, scratch, options.value_len_max, 400, 0);
    const segments_before = try fx.wal_count(tmp.dir, fx.sub_path);
    try testing.expect(segments_before >= 2);
    try db.checkpoint();
    try testing.expectEqual(@as(u32, 1), try fx.wal_count(tmp.dir, fx.sub_path));
    try fx.fill(&db, scratch, options.value_len_max, 100, 1); // Frames past the checkpoint.
    try fx.crash_copy(tmp.dir, fx.sub_path, crash_name);
    db.close();

    try testing.expect(try wal_lsn_of(&tmp, crash_name, options) != 0);
    var rec = try open_named(&tmp, crash_name, options);
    defer rec.close();

    var key_buf: [8]u8 = undefined;
    for (0..400) |n| { // 0 ..< 100 are generation 1, the rest generation 0.
        const gen: u32 = if (n < 100) 1 else 0;
        const want = fx.value_of(scratch, options.value_len_max, @intCast(n), gen);
        const got = (try rec.get(fx.key_of(&key_buf, @intCast(n)))).?;
        try testing.expectEqualSlices(u8, want, got);
    }
}

/// True when the log has every segment it may have.
fn log_is_full(tmp: *testing.TmpDir, options: fx.Options) !bool {
    var sub = tmp.dir.openDir(testing.io, fx.sub_path, .{}) catch return false; // Not made yet.
    sub.close(testing.io);
    const count = try fx.wal_count(tmp.dir, fx.sub_path);
    assert(count >= 1);
    assert(count <= options.wal_segments_max);
    return count == options.wal_segments_max;
}

/// `Io` that fails every deletion, as a crash between a checkpoint and its reclaim would.
fn no_deletes(fio: *fault_io.FaultIo) std.Io {
    fault_io.FaultIo.init(fio, testing.io, .{
        .write = .none,
        .read = .none,
        .after_calls = 0,
        .delete_fail_after = 0,
    });
    assert(fio.delete_calls == 0);
    assert(fio.plan.delete_fail_after != null);
    return fio.io();
}

test "recover: a reclaim cut short by a crash does not stop later writes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = small_log_options();
    const scratch = try testing.allocator.alloc(u8, options.value_len_max);
    defer testing.allocator.free(scratch);
    var fio: fault_io.FaultIo = undefined;
    const io = no_deletes(&fio);
    // Each run ends in a checkpoint that is durable and reclaims nothing; the runs after the
    // first few get one put done each, until that put needs the last segment.
    for (0..1000) |_| {
        if (try log_is_full(&tmp, options)) break;
        var db = try Db.open(io, testing.allocator, tmp.dir, fx.sub_path, options);
        defer db.close();
        db.state.cp.reclaim_lsn = 0; // Leaves the last reclaim as it is: the case under test.
        for (0..100) |_| {
            fx.fill(&db, scratch, options.value_len_max, 100, 0) catch |err| {
                try testing.expect(err == error.AccessDenied); // From the checkpoint of a put.
                break;
            };
        } else return error.TestUnexpectedResult;
    } else return error.TestUnexpectedResult;

    // Clean, because the last checkpoint is durable, and yet the log is full.
    const left = try fx.wal_count(tmp.dir, fx.sub_path);
    var db = try open_named(&tmp, fx.sub_path, options);
    defer db.close();
    try fx.fill(&db, scratch, options.value_len_max, 100, 1);
    try testing.expect(try fx.wal_count(tmp.dir, fx.sub_path) < left);
    try fx.check(&db, scratch, options.value_len_max, 100, 1, true);
}

test "recover: checkpoint keeps the log bounded, a clean one is a no-op" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = small_log_options();
    const scratch = try testing.allocator.alloc(u8, options.value_len_max);
    defer testing.allocator.free(scratch);

    var db = try open_named(&tmp, fx.sub_path, options);
    try db.checkpoint(); // Fresh and clean: nothing to do.
    try testing.expectEqual(@as(u32, 1), try fx.wal_count(tmp.dir, fx.sub_path));
    for (0..4) |round| {
        try fx.fill(&db, scratch, options.value_len_max, 400, @intCast(round));
        const live = try fx.wal_count(tmp.dir, fx.sub_path);
        try testing.expect(live >= 2);
        try testing.expect(live < options.wal_segments_max);
        try db.checkpoint();
        try testing.expectEqual(@as(u32, 1), try fx.wal_count(tmp.dir, fx.sub_path));
    }
    const before = try fx.pages_bytes(tmp.dir, fx.sub_path);
    defer testing.allocator.free(before);

    try db.checkpoint(); // Clean again: not even a checkpoint frame.
    const after = try fx.pages_bytes(tmp.dir, fx.sub_path);
    defer testing.allocator.free(after);

    try testing.expectEqualSlices(u8, before, after);
    try fx.crash_copy(tmp.dir, fx.sub_path, crash_name); // A crash right after a checkpoint.
    db.close();

    var rec = try open_named(&tmp, crash_name, options);
    defer rec.close();

    try fx.check(&rec, scratch, options.value_len_max, 400, 3, true);
}

test "recover: checkpoint frees the page ids a delete left pending" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = fx.options(512, .none);
    const scratch = try testing.allocator.alloc(u8, options.value_len_max);
    defer testing.allocator.free(scratch);

    var db = try open_named(&tmp, fx.sub_path, options);
    defer db.close();

    try fx.fill(&db, scratch, options.value_len_max, 400, 0);
    try db.checkpoint();
    var key_buf: [8]u8 = undefined;
    var n: u32 = 0;
    while (db.pending_frees() == 0) : (n += 1) {
        try testing.expect(n < 400);
        try testing.expect(try db.delete(fx.key_of(&key_buf, n)));
    }
    try db.checkpoint();
    try testing.expectEqual(@as(u32, 0), db.pending_frees());
    try testing.expect((try db.get(fx.key_of(&key_buf, 399))) != null);
}

fn emptied_log(flush_first: bool, remove_dir: bool) !void {
    assert(crash_name.len >= 1);
    assert(!std.mem.eql(u8, crash_name, fx.sub_path));
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = fx.options(512, .none);
    var db = try open_named(&tmp, fx.sub_path, options);
    try db.put("alpha", "one");
    if (flush_first) try db.flush(); // `wal_lsn` is not 0 then.
    try fx.crash_copy(tmp.dir, fx.sub_path, crash_name);
    db.close();

    const wal_lsn = try wal_lsn_of(&tmp, crash_name, options);
    try testing.expectEqual(flush_first, wal_lsn != 0);
    var sub = try tmp.dir.openDir(testing.io, crash_name, .{ .iterate = true });
    defer sub.close(testing.io);

    const before = try fx.pages_bytes(tmp.dir, crash_name);
    defer testing.allocator.free(before);

    try sub.deleteFile(testing.io, "wal/wal-00000001.log");
    if (remove_dir) try sub.deleteDir(testing.io, "wal");
    try testing.expectError(error.Corrupted, open_named(&tmp, crash_name, options));
    const after = try fx.pages_bytes(tmp.dir, crash_name);
    defer testing.allocator.free(after);

    try testing.expectEqualSlices(u8, before, after); // Nothing was replayed or repaired.
}

test "recover: an emptied wal is Corrupted beside wal_lsn 0 and not 0, pages unchanged" {
    try emptied_log(false, false);
    try emptied_log(true, false);
}

test "recover: a deleted wal directory is Corrupted beside wal_lsn 0 and not 0" {
    try emptied_log(false, true);
    try emptied_log(true, true);
}

test "recover: a sealed page 1 of another type is Corrupted" {
    const types = [_]header.Type{ .free_trunk, .btree_overflow };
    for (types) |page_type| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();

        const options = fx.options(512, .none);
        var db = try open_named(&tmp, fx.sub_path, options);
        try db.put("k", "v");
        db.close();

        var sub = try tmp.dir.openDir(testing.io, fx.sub_path, .{ .iterate = true });
        defer sub.close(testing.io);

        var pm: manager.PageManager = undefined;
        try manager.PageManager.open(&pm, testing.io, sub, "pages.db", .{
            .page_size = 512,
            .page_count_max = options.page_count_max,
            .sync_policy = .none,
        });
        var page: [512]u8 = @splat(0);
        try pm.write(testing.io, @fromBackingInt(1), &page, .{ .page_type = page_type, .lsn = 0 });
        try pm.sync(testing.io);
        pm.close(testing.io);
        try testing.expectError(error.Corrupted, open_named(&tmp, fx.sub_path, options));
    }
}

/// Overwrites `bytes.len` bytes of `<sub>/<path>` at `offset`; the database must not be open.
fn poke(
    tmp: *testing.TmpDir,
    sub_path: []const u8,
    path: []const u8,
    offset: u64,
    bytes: []const u8,
) !void {
    assert(sub_path.len >= 1);
    assert(bytes.len >= 1);
    var sub = try tmp.dir.openDir(testing.io, sub_path, .{ .iterate = true });
    defer sub.close(testing.io);

    var file = try sub.openFile(testing.io, path, .{ .mode = .read_write });
    defer file.close(testing.io);

    try file.writePositionalAll(testing.io, bytes, offset);
}

test "recover: a zeroed (Unwritten) page 1 is Corrupted, pages unchanged" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = fx.options(512, .none);
    var db = try open_named(&tmp, fx.sub_path, options);
    try db.put("k", "v");
    db.close();

    const zeros: [512]u8 = @splat(0);
    try poke(&tmp, fx.sub_path, "pages.db", 512, &zeros); // Page 1 starts at 1 * page_size.
    const before = try fx.pages_bytes(tmp.dir, fx.sub_path);
    defer testing.allocator.free(before);

    try testing.expectError(error.Corrupted, open_named(&tmp, fx.sub_path, options));
    const after = try fx.pages_bytes(tmp.dir, fx.sub_path);
    defer testing.allocator.free(after);

    try testing.expectEqualSlices(u8, before, after);
}

test "recover: a flipped byte in a mid-log frame fails open, also on reopen" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = fx.options(4096, .none);
    var db = try open_named(&tmp, fx.sub_path, options);
    for (0..8) |n| {
        var key_buf: [8]u8 = undefined;
        try db.put(fx.key_of(&key_buf, @intCast(n)), "value");
    }
    try fx.crash_copy(tmp.dir, fx.sub_path, crash_name);
    db.close();

    const log_path = "wal/wal-00000001.log";
    var sub = try tmp.dir.openDir(testing.io, crash_name, .{ .iterate = true });
    defer sub.close(testing.io);

    const size = (try sub.statFile(testing.io, log_path, .{})).size;
    try testing.expect(size >= 4096 * 4); // Eight page-image frames: the middle is inside one.
    var flipped: [1]u8 = undefined;
    var log = try sub.openFile(testing.io, log_path, .{ .mode = .read_write });
    defer log.close(testing.io);

    const at = @divFloor(size, 2);
    try testing.expectEqual(@as(usize, 1), try log.readPositionalAll(testing.io, &flipped, at));
    flipped[0] ^= 0xff;
    try log.writePositionalAll(testing.io, &flipped, at);
    if (open_named(&tmp, crash_name, options)) |*opened| {
        var rec = opened.*;
        rec.close();
        return error.TestUnexpectedResult; // A damaged mid-log frame must not open.
    } else |err| switch (err) {
        error.Corrupted, error.ChecksumMismatch => {},
        else => return err,
    }
    // The intact frames before the damaged one were redone (redo is idempotent, so a partial
    // replay is safe), hence the page file may differ from before; the reopen must fail alike.
    if (open_named(&tmp, crash_name, options)) |*opened| {
        var rec = opened.*;
        rec.close();
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.Corrupted, error.ChecksumMismatch => {},
        else => return err,
    }
}

test "recover: a torn log tail is repaired and the last put is lost" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = fx.options(4096, .none);
    var db = try open_named(&tmp, fx.sub_path, options);
    try db.put("a", "1");
    try db.put("b", "2");
    try db.put("c", "3");
    try fx.crash_copy(tmp.dir, fx.sub_path, crash_name);
    db.close();

    var sub = try tmp.dir.openDir(testing.io, crash_name, .{ .iterate = true });
    defer sub.close(testing.io);

    var segment = try sub.openFile(testing.io, "wal/wal-00000001.log", .{ .mode = .read_write });
    const size = try segment.length(testing.io);
    try segment.setLength(testing.io, size - 3); // The last frame loses its tail.
    segment.close(testing.io);

    var rec = try open_named(&tmp, crash_name, options);
    try testing.expectEqualStrings("1", (try rec.get("a")).?);
    try testing.expectEqualStrings("2", (try rec.get("b")).?);
    try testing.expect((try rec.get("c")) == null);
    try rec.put("d", "4"); // The writer continues at the repaired tail.
    rec.close();

    rec = try open_named(&tmp, crash_name, options);
    defer rec.close();

    try testing.expectEqualStrings("2", (try rec.get("b")).?);
    try testing.expectEqualStrings("4", (try rec.get("d")).?);
    try testing.expect((try rec.get("c")) == null);
}

/// A crash image with three acknowledged puts; returns where the frames of the last one start
/// and end in segment 1.
fn three_puts(tmp: *testing.TmpDir, options: fx.Options) ![2]u64 {
    assert(options.page_size >= 512);
    assert(options.sync_policy == .none);
    var db = try open_named(tmp, fx.sub_path, options);
    defer db.close();
    try db.put("a", "1");
    try db.put("b", "2");
    const start = db.state.writer.position();
    try db.put("c", "3");
    const end = db.state.writer.position();
    assert(start.segment_index == 1 and end.segment_index == 1);
    try fx.crash_copy(tmp.dir, fx.sub_path, crash_name);
    return .{ start.offset, end.offset };
}

/// Inverts `len` bytes at `from` in segment 1 of the crash image; a second call undoes it.
fn invert(tmp: *testing.TmpDir, from: u64, len: usize) !void {
    var bytes: [512]u8 = undefined;
    assert(len >= 1);
    assert(len <= bytes.len);
    var sub = try tmp.dir.openDir(testing.io, crash_name, .{});
    defer sub.close(testing.io);
    const segment = try sub.openFile(testing.io, "wal/wal-00000001.log", .{ .mode = .read_write });
    defer segment.close(testing.io);

    const read = try segment.readPositionalAll(testing.io, bytes[0..len], from);
    try testing.expectEqual(len, read);
    for (bytes[0..len]) |*byte| byte.* = ~byte.*;
    try segment.writePositionalAll(testing.io, bytes[0..len], from);
}

test "recover: damage to the pages of the last acknowledged put is reported, never cut off" {
    // The commit frame after them is intact, and it was written only once they were durable:
    // so they reached the disk and were damaged there. A torn tail has no such frame.
    for ([_]u32{ 512, 4096 }) |page_size| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const options = fx.options(page_size, .none);
        const group = try three_puts(&tmp, options);
        const commit_len = 25;
        var at = group[0];
        for (0..64) |_| {
            if (at + commit_len >= group[1]) break;
            const len: usize = @intCast(@min(512, group[1] - commit_len - at));
            try invert(&tmp, at, len);
            for (0..2) |_| { // The second open finds it as the first one did.
                if (open_named(&tmp, crash_name, options)) |opened| {
                    var db = opened;
                    db.close();
                    return error.TestExpectedError;
                } else |err| switch (err) {
                    error.ChecksumMismatch, error.Corrupted => {},
                    else => return err,
                }
            }
            try invert(&tmp, at, len);
            at += len;
        } else return error.TestUnexpectedResult;
        var rec = try open_named(&tmp, crash_name, options); // Whole again.
        defer rec.close();
        try testing.expectEqualStrings("3", (try rec.get("c")).?);
    }
}

test "recover: damage to the last commit frame takes its whole put, and only that" {
    // Known limit (ADR-0003 section 8): a damaged last frame cannot be told from a torn one.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const options = fx.options(512, .none);
    const group = try three_puts(&tmp, options);
    try invert(&tmp, group[1] - 8, 8);

    var rec = try open_named(&tmp, crash_name, options);
    defer rec.close();
    try testing.expectEqualStrings("1", (try rec.get("a")).?);
    try testing.expectEqualStrings("2", (try rec.get("b")).?);
    try testing.expect((try rec.get("c")) == null);
}

test "recover: damage to an acknowledged commit frame under a put in flight is reported" {
    // The put behind it was only written because the damaged frame was durable.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const options = fx.options(512, .none);
    const group = try three_puts(&tmp, options);
    {
        var sub = try tmp.dir.openDir(testing.io, crash_name, .{});
        defer sub.close(testing.io);
        const log = try sub.openFile(testing.io, "wal/wal-00000001.log", .{ .mode = .read_write });
        defer log.close(testing.io);
        try log.setLength(testing.io, group[1] - 25); // Killed before the last commit frame.
    }
    try invert(&tmp, group[0] - 8, 8);
    try testing.expectError(error.ChecksumMismatch, open_named(&tmp, crash_name, options));

    try invert(&tmp, group[0] - 8, 8); // Whole again: only the put in flight goes.
    var rec = try open_named(&tmp, crash_name, options);
    defer rec.close();
    try testing.expectEqualStrings("2", (try rec.get("b")).?);
    try testing.expect((try rec.get("c")) == null);
}

test "recover: no allocation after a recovering open, checkpoint included" {
    for (fx.sizes) |page_size| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();

        const options = fx.options(page_size, .none);
        const count = fx.key_count(page_size);
        const scratch = try testing.allocator.alloc(u8, options.value_len_max);
        defer testing.allocator.free(scratch);

        var db = try open_named(&tmp, fx.sub_path, options);
        try fx.fill(&db, scratch, options.value_len_max, count, 0);
        try fx.crash_copy(tmp.dir, fx.sub_path, crash_name);
        db.close();

        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var rec = try Db.open(testing.io, failing.allocator(), tmp.dir, crash_name, options);
        failing.fail_index = failing.alloc_index; // Replay's scratch is freed by now.
        try fx.check(&rec, scratch, options.value_len_max, count, 0, true);
        try fx.delete_odd(&rec, count);
        try rec.checkpoint();
        try fx.fill(&rec, scratch, options.value_len_max, count, 1);
        rec.close();
        try testing.expectEqual(failing.alloc_index, failing.fail_index);
    }
}

test "recover: OutOfMemory at every allocation of a recovering open leaves it replayable" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const options = fx.options(512, .none);
    const scratch = try testing.allocator.alloc(u8, options.value_len_max);
    defer testing.allocator.free(scratch);

    var db = try open_named(&tmp, fx.sub_path, options);
    try fx.fill(&db, scratch, options.value_len_max, 100, 0);
    try fx.crash_copy(tmp.dir, fx.sub_path, crash_name);
    db.close();

    var succeeded = false;
    for (0..64) |fail_at| { // Bound: `open` makes far fewer than 64 allocations.
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        const gpa = failing.allocator();
        var rec = Db.open(testing.io, gpa, tmp.dir, crash_name, options) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try fx.check(&rec, scratch, options.value_len_max, 100, 0, true);
        rec.close();
        succeeded = true;
        break;
    }
    try testing.expect(succeeded);
}
