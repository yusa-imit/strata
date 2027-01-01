//! Creating, opening and recovering a store (ADR-0006 sections 3 and 7).
//!
//! Creating: page 0 first, then the meta page, then page 0 again with `log_start_lsn`, a sync after
//! each. All of it happens in a file with a name of its own, `NAME-new`, which gets the right name
//! last: a power cut on the way can leave anything in it, and the next `open` begins it anew.
//!
//! Only a file that is there already and has nothing in it is filled in its place, which keeps its
//! owner and its permissions, and so is one that a link names. If its page 0 has no
//! `log_start_lsn`, it was never finished, so it is finished now; nobody can have put anything into
//! it.
//!
//! Recovering: page 0 names a log (`wal_lsn`), so the store was not closed. The log is read from
//! there; each `commit` frame makes the images since its `first_lsn` the last word on their pages,
//! and images that no commit names are passed over. Then the log is synced, because a process that
//! was killed may leave frames that the disk does not have yet, and what comes from them must not
//! outlive them. The last images go into the page file and the log is retired, just as `close` does
//! it. A crash on the way starts the same again.
//!
//! Allocation: the parts of the store, and while recovering the log reader and a table with the
//! pages in the log, from `gpa`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const file = @import("../file/file.zig");
const platform = @import("../file/platform.zig");
const header = @import("../page/header.zig");
const manager = @import("../page/manager.zig");
const frame = @import("../wal/frame.zig");
const Reader = @import("../wal/reader.zig").Reader;
const Recovery = @import("../wal/recovery.zig").Recovery;
const segment = @import("../wal/segment.zig");
const disk_mod = @import("disk.zig");
const errors = @import("errors.zig");
const log_dir = @import("log_dir.zig");
const meta_page = @import("meta.zig");
const Shard = @import("shard.zig").Shard;
const store_mod = @import("store.zig");
const write_back = @import("write_back.zig");

const Lsn = frame.Lsn;
const Error = errors.Error;
const Options = store_mod.Options;
const Store = store_mod.Store;
const PageManager = manager.PageManager;
const map = errors.map;

/// The name of a store that is not complete yet has this at its end.
pub const new_suffix = "-new";

/// Random logs begin between these: far from 0, with room for `2^62` bytes after them.
const log_start_min: Lsn = 1 << 32;
const log_start_max: Lsn = 1 << 62;

/// Sets the parts in memory. `disk` and `committed` are for the caller.
fn init_memory(
    target: *Store,
    gpa: Allocator,
    options: Options,
    page_size: u32,
    cache_pages_max: u32,
) Error!void {
    assert(header.page_size_valid(page_size));
    assert(cache_pages_max >= 1);
    const scratch = try gpa.alloc(u8, page_size);
    errdefer gpa.free(scratch);

    const count = std.math.floorPowerOfTwo(u32, @min(cache_pages_max, store_mod.shards_max));
    const shards = try gpa.alloc(Shard, count);
    const frames_max = 1 + @divFloor(cache_pages_max - 1, count); // Rounded up.
    for (shards) |*shard| shard.* = .init(page_size, frames_max);
    target.* = .{
        .gpa = gpa,
        .options = options,
        .page_size = page_size,
        .disk = null,
        .mutex = .init,
        .moving = .init,
        .turn = .init,
        .writing = false,
        .waiting = 0,
        .handed = false,
        .committed = 0,
        .finishing = 0,
        .finished = .init,
        .snapshots = .empty,
        .shards = shards,
        .scratch = scratch,
        .write_back_at = options.write_back_bytes,
        .is_log_long = false,
        .proposals = .none,
        .settled = .init,
        .stats = .{},
    };
    target.check_invariants();
}

/// See `Store.open_memory`.
pub fn open_memory(target: *Store, gpa: Allocator, options: Options) Error!void {
    try init_memory(target, gpa, options, options.page_size, std.math.maxInt(u32));
    errdefer target.deinit_memory();

    const id = @backingInt(meta_page.id);
    const shard = target.shard_of(id);
    try shard.versions.reserve(gpa, 1);
    try shard.frames.reserve(gpa, 1);
    const page = try gpa.alloc(u8, options.page_size);
    encode_initial_meta(page);
    begin_at(target, 1);
    shard.versions.add(id, target.committed, 0);
    shard.frames.adopt(gpa, .{ .id = id, .lsn = target.committed }, page);
    assert(shard.versions.count == 1);
    assert(target.disk == null);
}

/// Commit `lsn` is the last one, and everybody may see it. Nobody else is here yet.
fn begin_at(store: *Store, lsn: Lsn) void {
    assert(store.committed == 0);
    assert(store.finishing == 0);
    store.committed = lsn;
    store.snapshots.advance(lsn);
}

fn encode_initial_meta(page: []u8) void {
    assert(page.len >= header.page_size_min);
    const meta: meta_page.Meta = .initial;
    meta.encode(page);
    header.encode(page, meta_page.id, .{ .page_type = .store_meta, .lsn = 0 });
    assert(header.peek(page).page_type == .store_meta);
}

/// See `Store.open`. The caller has blocked cancelation.
pub fn open(
    target: *Store,
    io: Io,
    gpa: Allocator,
    dir: Io.Dir,
    name: []const u8,
    options: Options,
) Error!void {
    assert(name.len >= 1);
    options.check();
    if (name.len + log_dir.suffix.len > log_dir.name_bytes_max) return error.InputOutput;
    var pages: PageManager = undefined;
    try open_pages(&pages, io, dir, name, options);
    // The disk takes the page file over below; until then it is closed here.
    const log_name = std.mem.concat(gpa, u8, &.{ name, log_dir.suffix }) catch |err| {
        pages.close(io);
        return err;
    };
    init_memory(target, gpa, options, pages.page_size, options.cache_pages_max) catch |err| {
        gpa.free(log_name);
        pages.close(io);
        return err;
    };
    errdefer target.deinit_memory();
    target.disk = .{
        .parent = dir,
        .log_name = log_name,
        .log_segment_bytes_max = options.log_segment_bytes_max,
        .pages = pages,
        .log = null,
        .needed_from = 0,
        .failed = false,
        .is_page0_sure = false,
        .lock = .init,
        .log_use = .init,
        .files = .empty,
        .held = .empty,
        .is_behind = false,
        .page_end = pages.page_count,
    };
    const disk = &target.disk.?;
    errdefer disk.close(io, gpa);

    if (pages.wal_lsn == 0) {
        // The last commit is somewhere before; no snapshot has to know where.
        begin_at(target, pages.log_start_lsn - 1);
    } else try recover(target, io);
    try check_meta(target, io);
}

/// The page file, opened and locked, and complete but for what is in its log.
fn open_pages(
    target: *PageManager,
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    options: Options,
) Error!void {
    assert(name.len >= 1);
    var page_options: manager.Options = .{
        .page_size = options.page_size,
        // `Transaction.create` minds the limit. What is committed already has to fit.
        .page_count_max = std.math.maxInt(u32),
        .sync_policy = options.sync_policy,
    };
    switch (try peek(io, dir, name, options)) {
        .missing => return create_pages(target, io, dir, name, page_options, options),
        .empty => PageManager.create(target, io, dir, name, page_options) catch |err|
            return map(err),
        .page_size => |page_size| {
            page_options.page_size = page_size;
            PageManager.open(target, io, dir, name, page_options) catch |err| return map(err);
        },
    }
    errdefer target.close(io);

    const is_new = target.page_count == 1 and target.wal_lsn == 0 and target.log_start_lsn == 0;
    if (is_new) try finish_creation(target, io, options);
    if (target.log_start_lsn == 0) return error.Corrupted; // A page file, but not of a store.
    if (target.page_count < meta_page.page_count_min) return error.Corrupted;
    assert(target.freelist_head == null or target.wal_lsn != 0 or target.page_count >= 2);
}

/// Makes the page file `name`, which is not there, or nothing at all.
fn create_pages(
    target: *PageManager,
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    page_options: manager.Options,
    options: Options,
) Error!void {
    assert(options.create);
    assert(name.len >= 1);
    var buffer: [log_dir.name_bytes_max]u8 = undefined;
    const new_name = std.fmt.bufPrint(&buffer, "{s}{s}", .{ name, new_suffix }) catch {
        return error.InputOutput;
    };
    const handle = file.File.open(io, dir, new_name, .{
        .create = true,
        .sync_policy = options.sync_policy,
    }) catch |err| return map(err);
    errdefer handle.close(io); // Which gives back the lock.

    handle.tryLock(io, .exclusive) catch |err| return map(err);
    // Whoever had the lock before can have given the file its name in the meantime.
    if (dir.access(io, name, .{})) |_| return error.WouldBlock else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.InputOutput,
    }
    errdefer dir.deleteFile(io, new_name) catch {}; // The next `open` would begin it anew.
    handle.setLength(io, 0) catch |err| return map(err);
    PageManager.create_in(target, io, handle, page_options, 0) catch |err| return map(err);
    try finish_creation(target, io, options);
    dir.rename(new_name, dir, name, io) catch return error.InputOutput;
    if (options.sync_policy != .none) {
        platform.sync_parent(io, dir, name) catch |err| return map(err);
    }
    assert(target.log_start_lsn != 0);
}

const Found = union(enum) {
    missing,
    /// There is nothing in it but the zeros of a creation that a crash cut short.
    empty,
    page_size: u32,
};

/// What the file `name` is. The first two have to be created.
fn peek(io: Io, dir: Io.Dir, name: []const u8, options: Options) Error!Found {
    assert(name.len >= 1);
    const handle = file.File.open(io, dir, name, .{ .mode = .read_write }) catch |err| {
        if (err != error.FileNotFound or !options.create) return map(err);
        // A link to a file that is not there: the store belongs where the link points to.
        _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return .missing;
        return .empty;
    };
    defer handle.close(io);

    const length = handle.length(io) catch |err| return map(err);
    var prefix: [header.page_size_min]u8 = @splat(0);
    const size: usize = @intCast(@min(length, prefix.len));
    handle.readAtAll(io, prefix[0..size], 0) catch |err| return map(err);
    const is_blank = length <= header.page_size_max and std.mem.allEqual(u8, &prefix, 0);
    if (is_blank) {
        if (!options.create) return error.Corrupted;
        if (length == 0) return .empty;
        if (!(segment.zero_from(io, handle, 0, length) catch |err| return map(err))) {
            return error.Corrupted;
        }
        handle.setLength(io, 0) catch |err| return map(err);
        return .empty;
    }
    assert(length >= 1);
    if (size < prefix.len) return error.Corrupted;
    return .{ .page_size = header.peek_page_size(&prefix) catch |err| return map(err) };
}

/// The second half of the creation: the meta page, then the place of the first log.
fn finish_creation(pages: *PageManager, io: Io, options: Options) Error!void {
    assert(pages.page_count == 1);
    assert(options.page_count_max > meta_page.page_count_min);
    var buffer: [header.page_size_max]u8 = @splat(0);
    const page = buffer[0..pages.page_size];
    encode_initial_meta(page);
    pages.ensure_page_count(io, meta_page.page_count_min) catch |err| return map(err);
    pages.write_image(io, meta_page.id, page) catch |err| return map(err);
    pages.sync_writes(io) catch |err| return map(err);
    var start_lsn = options.log_start_lsn;
    if (start_lsn == 0) {
        var random: [8]u8 = undefined;
        io.random(&random);
        const span = log_start_max - log_start_min;
        start_lsn = log_start_min + std.mem.readInt(u64, &random, .little) % span;
    }
    pages.detach_log(io, start_lsn) catch |err| return map(err);
    pages.sync(io) catch |err| return map(err);
    assert(pages.log_start_lsn == start_lsn);
}

/// The meta page must be readable, or nothing else is of any use.
fn check_meta(store: *Store, io: Io) Error!void {
    const view = try store.read(io, @backingInt(meta_page.id), store.committed);
    defer store.release(io, view);

    const meta = try meta_page.Meta.decode(view.bytes);
    assert(meta.page_count >= meta_page.page_count_min);
    assert(store.versions_count(io) == 0); // The page file has it all.
}

/// What the log says, frame by frame.
const Scan = struct {
    gpa: Allocator,
    page_size: u32,
    /// Images since the last commit, in the order of the log.
    pending: std.ArrayList(Pending) = .empty,
    /// Where the last committed image of each page is.
    latest: std.AutoHashMapUnmanaged(u32, Lsn) = .empty,
    /// The last commit, or 0.
    committed: Lsn = 0,

    const Pending = struct { id: u32, lsn: Lsn, at: Lsn };

    fn deinit(self: *Scan) void {
        assert(self.committed < frame.lsn_limit);
        assert(self.latest.count() == 0 or self.committed > 0);
        self.pending.deinit(self.gpa);
        self.latest.deinit(self.gpa);
    }

    fn take(self: *Scan, got: frame.Frame) Error!void {
        assert(got.lsn > self.committed);
        switch (got.frame_type) {
            .page_images => try self.take_images(got),
            .commit => {
                const first_lsn = frame.commit_first_lsn(got.payload);
                if (first_lsn <= self.committed) return error.Corrupted;
                for (self.pending.items) |image| {
                    if (image.lsn < first_lsn) continue; // Of a transaction that came to nothing.
                    try self.latest.put(self.gpa, image.id, image.at);
                }
                self.pending.clearRetainingCapacity();
                self.committed = got.lsn;
                assert(self.pending.items.len == 0);
            },
            .synced => {},
            .record, .page_image, .checkpoint, .part, _ => return error.Corrupted,
        }
    }

    fn take_images(self: *Scan, got: frame.Frame) Error!void {
        assert(got.frame_type == .page_images);
        const count = std.mem.readInt(u32, got.payload[0..4], .little);
        const page_size = std.mem.readInt(u32, got.payload[4..8], .little);
        if (page_size != self.page_size) return error.Corrupted;
        assert(count >= 1); // `frame.decode` has checked the layout.
        for (0..count) |index| {
            const position: u32 = @intCast(index);
            const at = disk_mod.image_at(got.lsn, page_size, position);
            const offset: usize = @intCast(at - got.lsn - frame.frame_header_size);
            const id = std.mem.readInt(u32, got.payload[offset - 4 ..][0..4], .little);
            try self.pending.append(self.gpa, .{ .id = id, .lsn = got.lsn, .at = at });
        }
    }
};

/// Brings the page file to the last commit in the log and retires the log.
fn recover(store: *Store, io: Io) Error!void {
    const disk = &store.disk.?;
    const gpa = store.gpa;
    assert(disk.pages.wal_lsn != 0);
    const dir = disk.parent.openDir(io, disk.log_name, .{ .iterate = true }) catch |err| {
        return switch (err) {
            error.FileNotFound, error.NotDir => error.LogMissing,
            else => |other| map(other),
        };
    };
    var is_open = true;
    defer if (is_open) dir.close(io);

    const options: segment.Options = .{
        .segments_max = disk_mod.segments_max,
        .sync_policy = disk.pages.file.sync_policy,
        .tail_rule = .synced_frames,
    };
    var scan: Scan = .{ .gpa = gpa, .page_size = store.page_size };
    defer scan.deinit();

    const end_lsn = try read_log(store, io, dir, options, &scan);
    Recovery.sync_log(io, gpa, dir, options) catch |err| return map(err);
    // From here on `write_all` does what it does for any store.
    begin_at(store, if (scan.committed == 0) disk.pages.wal_lsn - 1 else scan.committed);
    var it = scan.latest.iterator();
    while (it.next()) |entry| {
        const versions = &store.shard_of(entry.key_ptr.*).versions; // Nobody else is here yet.
        try versions.reserve(gpa, 1);
        versions.add(entry.key_ptr.*, store.committed, entry.value_ptr.*);
    }
    try write_back.write_all(store, io);
    try disk.detach(io, end_lsn + 1);
    disk.files.forget(io, null);
    is_open = false;
    disk.delete_log(io, dir);
    assert(disk.log == null);
}

/// Reads the log from where page 0 needs it, notes its segments for later reads, and returns the
/// LSN where it ends. `LogMissing` when it is not the log that page 0 means.
fn read_log(
    store: *Store,
    io: Io,
    dir: Io.Dir,
    options: segment.Options,
    scan: *Scan,
) Error!Lsn {
    const disk = &store.disk.?;
    const from = disk.pages.wal_lsn;
    assert(from >= frame.lsn_first);
    var reader: Reader = undefined;
    Reader.open(&reader, io, store.gpa, dir, options) catch |err| return map(err);
    defer reader.deinit(io, store.gpa);

    if (reader.live_count == 0) return error.LogMissing;
    if (reader.entries[0].first_lsn > from) return error.LogMissing;
    for (reader.entries[0..reader.live_count]) |entry| {
        try disk.files.add(store.gpa, dir, entry.index, entry.first_lsn);
    }
    var is_reached = false;
    while (true) {
        const found = reader.next(io) catch |err| switch (err) {
            error.TornWrite => break, // Where a crash cut the log.
            else => |other| return map(other),
        };
        const got = found orelse break;
        if (got.lsn < from) continue;
        if (!is_reached and got.lsn != from) return error.LogMissing; // Not a frame of this log.
        is_reached = true;
        try scan.take(got);
    }
    const end_lsn = reader.position().lsn;
    if (!is_reached and end_lsn != from) return error.LogMissing;
    assert(end_lsn >= from);
    return end_lsn;
}

test {
    _ = @import("create_test.zig"); // Contract tests live in their own files.
}
