//! Where a store keeps its pages (ADR-0006 sections 3 and 6): the page file, and beside it the log,
//! which exists only while it has something that the page file does not have. This file knows
//! bytes, LSNs and the order of syncs; which versions there are and who reads them is
//! `store.zig`'s.
//!
//! What page 0 says: `wal_lsn != 0` means that a log is there and is needed from that LSN on, which
//! is the start of a frame or the end of the log; `wal_lsn == 0` means that the page file is
//! complete, and that the next log begins at `log_start_lsn`, past every LSN that was ever used.
//!
//! Order of syncs. A log is named by page 0 before its first commit, so a log that is missing is
//! noticed. A commit is the images of its pages, then the `commit` frame, and one sync makes it
//! durable, together with all that are there by then (`TailRule.synced_frames`). A page image goes
//! to the page file only after that. `advance` moves `wal_lsn` forward only after the pages are
//! synced, and deletes segments only after page 0 is. `retire` deletes the log only after page 0
//! says that it is not needed. All that may happen beside somebody who writes into the log.
//!
//! Failures: after a failed sync of the log, or of the page 0 that names it, nobody knows what the
//! disk has, and `failed` stays true until `retire` has made an end of that log. When the sync was
//! that of somebody without the turn, `has_failed` finds out. A failed sync of
//! the page file is no harm to the log: the next attempt writes the same pages again.
//!
//! Commits that somebody else has to agree to first are not in the log but in `held`, with the LSNs
//! that they will have there. While there is one, the end of the log belongs to whoever calls
//! `release_held`, and the one who has the turn puts its frames behind the others in `held`.
//!
//! Thread-safety: `lock` guards `files`, `held` and `page_end`. `locate` and `read` may be called
//! by anyone. Whoever holds `Store.moving` owns the page file and page 0, and moves `needed_from`:
//! `begin_pages`, `write_page`, `sync_pages` and `advance` are for that one. Whoever has the
//! store's turn to write owns the end of the log, but for what `held` says, and calls the rest. To
//! make a log or an end of one, `start_log` and `retire`, takes both.
//! Allocation: the writer and its buffer while there is a log, and the list in `files`, from the
//! `gpa` of each call.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const file = @import("../file/file.zig");
const platform = @import("../file/platform.zig");
const header = @import("../page/header.zig");
const PageManager = @import("../page/manager.zig").PageManager;
const frame = @import("../wal/frame.zig");
const segment = @import("../wal/segment.zig");
const Reclaim = @import("../wal/reclaim.zig").Reclaim;
const Writer = @import("../wal/writer.zig").Writer;
const errors = @import("errors.zig");
const Held = @import("held.zig").Held;
const log_dir = @import("log_dir.zig");
const LogFiles = @import("log_files.zig").LogFiles;
const Hold = @import("log_files.zig").Hold;

const Lsn = frame.Lsn;
const Error = errors.Error;
const map = errors.map;

/// More segments than any log here gets; a reader allocates 16 bytes for each.
pub const segments_max: u32 = 1 << 16;
/// Images that go into one frame, unless the frame is full before.
const images_max: u32 = 64;
/// Zeros that the log writes ahead at a time. A commit of a few pages is about 12 KiB.
const zeros_ahead: u32 = 1 << 20;

/// A changed page on its way to the log.
pub const Image = struct { id: u32, bytes: []u8 };
/// `count` images went into the frame at `lsn`.
pub const Appended = struct { lsn: Lsn, count: u32 };
/// Where a version of a page is, held until `read` is through. `held` is an image that may get into
/// the log meanwhile.
pub const Place = union(enum) { log: Hold, held: Lsn, pages: u64 };
/// Whether a frame goes into the log now, or to those that wait for an agreement.
pub const Where = enum { log, held };

/// Where in the log the image number `position` of the `page_images` frame at `lsn` begins.
pub fn image_at(lsn: Lsn, page_size: u32, position: u32) Lsn {
    assert(position < frame.images_count_max);
    assert(header.page_size_valid(page_size));
    const before = frame.frame_header_size + frame.images_prefix_size + 4;
    return lsn + before + @as(u64, position) * (4 + page_size);
}

/// The log while there is one.
pub const Log = struct { dir: Io.Dir, writer: Writer, reclaim: Reclaim };

pub const Disk = struct {
    /// The directory of the page file; borrowed.
    parent: Io.Dir,
    /// Name of the log directory in `parent`.
    log_name: []const u8,
    log_segment_bytes_max: u64,
    pages: PageManager,
    log: ?*Log,
    /// With a log: what page 0 names, or will once a failed sync is repaired. Changed atomically,
    /// for the one who has the turn looks how long the log is.
    needed_from: Lsn,
    failed: bool,
    /// A commit that counts could not be put into the log. Atomic, for `release_held` sets it
    /// without the turn, and `has_failed` finds it.
    is_behind: bool,
    /// This process has seen a sync of page 0 succeed. One that it only read may be on the disk
    /// as it was before, if the sync of the process before has failed.
    is_page0_sure: bool,
    lock: Io.Mutex,
    /// Held by whoever syncs the log without having the turn, and by whoever makes an end of it or
    /// a new one. Before `lock`, if both are.
    log_use: Io.Mutex,
    files: LogFiles,
    held: Held,
    /// Pages that the page file has room for; `pages.page_count` for readers.
    page_end: u32,

    /// Asserts what the file header says about the parts of a disk.
    pub fn check_invariants(self: *const Disk) void {
        assert(self.pages.page_count >= 1);
        assert(self.page_end <= self.pages.page_count);
        assert(self.log_name.len > log_dir.suffix.len);
        if (self.log == null) {
            assert(self.pages.wal_lsn == 0);
            assert(!self.failed);
        } else assert(self.needed_from <= self.log.?.writer.next_lsn);
    }

    /// Where the version of page `id` is: its image at `at` in the log, or the page file for null.
    /// The caller makes sure that the version stays until this returned.
    pub fn locate(self: *Disk, io: Io, id: u32, at: ?Lsn) Error!Place {
        assert(id >= 1);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        if (at) |lsn| {
            if (self.held.first()) |first| if (lsn > first.lsn) return .{ .held = lsn };
            const hold = self.files.acquire(io, lsn) catch |err| return map(err);
            return .{ .log = hold };
        }
        if (id >= self.page_end) return error.Corrupted; // Named by a page, but never written.
        return .{ .pages = @as(u64, id) * self.pages.page_size };
    }

    /// Reads and verifies page `id` from a place that `locate` found, and gives the place back.
    pub fn read(self: *Disk, io: Io, id: u32, place: Place, buf: []u8) Error!void {
        assert(buf.len == self.pages.page_size);
        assert(id >= 1);
        now: switch (place) {
            .held => |at| {
                self.lock.lockUncancelable(io);
                const is_there = self.held.read(at, buf);
                self.lock.unlock(io);
                if (is_there) break :now;
                continue :now try self.locate(io, id, at); // The log has it by now.
            },
            .log => |hold| {
                const result = hold.read(io, buf);
                self.lock.lockUncancelable(io);
                self.files.release(io, hold);
                self.lock.unlock(io);
                result catch |err| return map(err);
            },
            .pages => |offset| {
                self.pages.file.readAtAll(io, buf, offset) catch |err| return map(err);
            },
        }
        const decoded = header.decode(buf, @fromBackingInt(id)) catch |err| return map(err);
        assert(decoded.page_type != .file_header);
    }

    /// True when the page file has only zeros at `offset`: a page that nobody has written yet.
    pub fn is_blank(self: *const Disk, io: Io, offset: u64, scratch: []u8) Error!bool {
        assert(scratch.len == self.pages.page_size);
        assert(offset % self.pages.page_size == 0);
        self.pages.file.readAtAll(io, scratch, offset) catch |err| return map(err);
        return std.mem.allEqual(u8, scratch, 0);
    }

    /// Makes sure that there is a log to write to, and that page 0 names it.
    pub fn start_log(self: *Disk, io: Io, gpa: Allocator) Error!void {
        self.check_invariants();
        assert(!self.failed);
        if (self.log != null) return;
        const start_lsn = self.pages.log_start_lsn;
        assert(self.needed_from <= start_lsn);
        // Before an old log goes: page 0 may name it on the disk.
        if (!self.is_page0_sure) try self.detach(io, start_lsn);
        const log = try self.create_log(io, gpa, start_lsn);
        self.log_use.lockUncancelable(io);
        self.log = log;
        self.log_use.unlock(io);
        @atomicStore(Lsn, &self.needed_from, start_lsn, .monotonic);
        // From here on page 0 may name the log, whether it says so or not.
        errdefer self.failed = true;

        self.pages.sync_again(); // Page 0 is all that a failed sync before can have lost.
        self.pages.set_wal_lsn(io, start_lsn) catch |err| return map(err);
        self.pages.sync(io) catch |err| return map(err);
        assert(self.pages.wal_lsn == start_lsn);
    }

    /// An empty log that nobody names yet. After an error nothing is open, but some of it may be on
    /// the disk, which `log_dir.clear` takes for what it is.
    fn create_log(self: *Disk, io: Io, gpa: Allocator, start_lsn: Lsn) Error!*Log {
        assert(start_lsn >= frame.lsn_first);
        assert(self.pages.wal_lsn == 0);
        log_dir.clear(io, self.parent, self.log_name, start_lsn) catch |err| return map(err);
        self.parent.createDir(io, self.log_name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |other| return map(other),
        };
        const policy = self.pages.file.sync_policy;
        if (policy != .none) {
            platform.sync_parent(io, self.parent, self.log_name) catch |err| return map(err);
        }
        const log = try gpa.create(Log);
        errdefer gpa.destroy(log);

        log.dir = self.parent.openDir(io, self.log_name, .{ .iterate = true }) catch |err| {
            return map(err);
        };
        errdefer log.dir.close(io);

        Writer.init(&log.writer, io, gpa, log.dir, .{
            .segments_max = segments_max,
            .sync_policy = policy,
            .tail_rule = .synced_frames,
            .segment_bytes_max = self.log_segment_bytes_max,
            .start_lsn = start_lsn,
            .zeros_ahead = zeros_ahead,
        }) catch |err| return map(err);
        errdefer log.writer.deinit(io, gpa);

        log.reclaim = .init(&log.writer);
        try self.note_segment(io, gpa, log);
        assert(log.writer.next_lsn == start_lsn);
        return log;
    }

    /// Lets readers find the images in the current segment, if it is new.
    fn note_segment(self: *Disk, io: Io, gpa: Allocator, log: *const Log) Error!void {
        const current = log.writer.current;
        assert(current.index >= 1);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        if (self.files.newest() == current.index) return;
        try self.files.add(gpa, log.dir, current.index, current.first_lsn);
        assert(self.files.newest() == current.index);
    }

    /// Where the next frame of the one who has the turn begins.
    fn next_frame(self: *Disk, io: Io, where: Where) Error!Lsn {
        const log = self.log.?;
        self.lock.lockUncancelable(io);
        const held_end = self.held.end();
        self.lock.unlock(io);
        if (held_end) |lsn| {
            assert(where == .held);
            return lsn;
        }
        // Nothing is held, so nobody else is at the end of the log.
        self.note_failure(log.writer.settle(io)) catch |err| return map(err);
        assert(log.writer.next_lsn >= frame.lsn_first);
        return log.writer.next_lsn;
    }

    /// Puts a frame at `lsn`, which `next_frame` has said.
    fn put_frame(
        self: *Disk,
        io: Io,
        gpa: Allocator,
        where: Where,
        lsn: Lsn,
        frame_type: frame.Type,
        parts: []const []const u8,
    ) Error!void {
        assert(parts.len >= 1);
        if (where == .held) {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            return self.held.push(gpa, lsn, frame_type, parts);
        }
        const log = self.log.?;
        const appended = log.writer.append_parts_settled(io, frame_type, parts);
        const actual_lsn = self.note_failure(appended) catch |err| return map(err);
        assert(actual_lsn == lsn); // Not even a new segment changes it.
        return self.note_segment(io, gpa, log);
    }

    /// Stamps the first of `images`, which are in ascending order of their ids, and appends them in
    /// one frame. Says how many they were. They count for nothing until a commit names them.
    pub fn append_images(
        self: *Disk,
        io: Io,
        gpa: Allocator,
        where: Where,
        images: []const Image,
    ) Error!Appended {
        assert(images.len >= 1);
        assert(!self.failed);
        const page_size = self.pages.page_size;
        const room = @divFloor(frame.payload_bytes_max - frame.images_prefix_size, 4 + page_size);
        const count: u32 = @intCast(@min(images.len, images_max, room));
        const lsn = try self.next_frame(io, where);

        var prefix: [frame.images_prefix_size]u8 = undefined;
        std.mem.writeInt(u32, prefix[0..4], count, .little);
        std.mem.writeInt(u32, prefix[4..8], page_size, .little);
        var ids: [images_max][4]u8 = undefined;
        var parts: [1 + 2 * images_max][]const u8 = undefined;
        parts[0] = &prefix;
        for (images[0..count], 0..) |image, position| {
            assert(image.bytes.len == page_size);
            const page_type = header.peek(image.bytes).page_type;
            const id: header.Id = @fromBackingInt(image.id);
            header.encode(image.bytes, id, .{ .page_type = page_type, .lsn = lsn });
            std.mem.writeInt(u32, &ids[position], image.id, .little);
            parts[1 + 2 * position] = &ids[position];
            parts[2 + 2 * position] = image.bytes;
        }
        try self.put_frame(io, gpa, where, lsn, .page_images, parts[0 .. 1 + 2 * count]);
        return .{ .lsn = lsn, .count = count };
    }

    /// As `append_commit`, for a commit that goes to the log only with `release_held`. After an
    /// error nothing has happened.
    pub fn hold_commit(self: *Disk, io: Io, gpa: Allocator, first_lsn: Lsn) Error!Lsn {
        assert(!self.failed);
        const lsn = try self.next_frame(io, .held);
        assert(first_lsn < lsn);
        const payload = frame.commit_payload(first_lsn);
        try self.put_frame(io, gpa, .held, lsn, .commit, &.{&payload});
        return lsn;
    }

    /// Puts the held frames up to the one at `upto` into the log. For one at a time, who does not
    /// need the turn. After an error `has_failed` is true.
    pub fn release_held(self: *Disk, io: Io, gpa: Allocator, upto: Lsn) Error!void {
        assert(upto < frame.lsn_limit);
        errdefer @atomicStore(bool, &self.is_behind, true, .release);
        while (true) {
            self.lock.lockUncancelable(io);
            const first = self.held.first();
            self.lock.unlock(io);
            const next = first orelse return;
            if (next.lsn > upto) return;
            // It stays where it is: whoever has the turn only puts others behind it.
            const log = self.log.?;
            const parts = [_][]const u8{next.payload};
            const lsn = log.writer.append_parts_settled(io, next.type, &parts) catch |err|
                return map(err);
            assert(lsn == next.lsn);
            try self.note_segment(io, gpa, log);
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            self.held.pop(gpa);
        }
    }

    /// Forgets the held frames from `lsn` on, whose commits do not come. For the one who has the
    /// turn, while nobody is in `release_held` for them.
    pub fn drop_held(self: *Disk, io: Io, gpa: Allocator, lsn: Lsn) void {
        assert(lsn >= frame.lsn_first);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        self.held.cut(gpa, lsn);
        if (self.held.first()) |first| assert(first.lsn < lsn);
    }

    /// Whether some frames wait for an agreement.
    pub fn has_held(self: *Disk, io: Io) bool {
        assert(self.pages.page_count >= 1);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        return self.held.first() != null;
    }

    /// Commits all images since `first_lsn`, the LSN of the first frame with one, and returns the
    /// LSN of the commit, which `sync_commits` makes durable. After an error the commit has
    /// not happened, but only once `failed` is false again: until then a crash may bring it back.
    pub fn append_commit(self: *Disk, io: Io, gpa: Allocator, first_lsn: Lsn) Error!Lsn {
        assert(first_lsn >= @atomicLoad(Lsn, &self.needed_from, .monotonic));
        assert(!self.failed);
        assert(!self.has_held(io));
        const log = self.log.?;
        assert(first_lsn < log.writer.next_lsn);
        const payload = frame.commit_payload(first_lsn);
        const lsn = log.writer.append(io, .commit, &payload) catch |err| {
            // A full disk took less than the frame; after any other error it may be there whole.
            if (map(err) != error.NoSpaceLeft or log.writer.failed) self.failed = true;
            return map(err);
        };
        errdefer self.failed = true;

        try self.note_segment(io, gpa, log);
        return lsn;
    }

    /// Whether a sync of the log has failed, perhaps one of somebody who does not have the turn.
    pub fn has_failed(self: *Disk) bool {
        const log = self.log orelse {
            assert(!self.failed);
            return false;
        };
        assert(log.writer.options.segments_max == segments_max);
        if (@atomicLoad(bool, &log.writer.failed, .acquire)) self.failed = true;
        if (@atomicLoad(bool, &self.is_behind, .acquire)) self.failed = true;
        return self.failed;
    }

    /// Everything in the log is durable, or `failed` is true.
    pub fn sync_log(self: *Disk, io: Io) Error!void {
        assert(!self.failed);
        const log = self.log orelse return; // `open` has synced the one that it writes back.
        assert(log.writer.last_lsn < log.writer.next_lsn);
        self.note_failure(log.writer.sync(io)) catch |err| return map(err);
    }

    /// The commit at `lsn` and those before it are durable. One sync does for all who wait here at
    /// a time. For anyone who holds `log_use` or `Store.moving`, or for whom `Store.finishing`
    /// keeps the log: it runs beside the one who has the turn.
    pub fn sync_commits(self: *Disk, io: Io, lsn: Lsn) Error!void {
        assert(lsn >= frame.lsn_first);
        const log = self.log orelse return; // The page file has them.
        // They were in the log before this one, of which the page file has all.
        if (lsn > @atomicLoad(Lsn, &log.writer.last_lsn, .acquire)) return;
        log.writer.commit(io, lsn) catch |err| return map(err);
    }

    /// Passes `result` on, and remembers it when the writer has failed for good. A sync of somebody
    /// else may fail at any time, so after a success that is for the next call to notice.
    fn note_failure(self: *Disk, result: anytype) @TypeOf(result) {
        assert(self.log != null);
        assert(!self.failed);
        if (result) |_| {} else |_| _ = self.has_failed();
        return result;
    }

    /// Bytes of log since `needed_from`. For whoever has the turn or holds `Store.moving`.
    pub fn log_length(self: *const Disk) u64 {
        const log = self.log orelse return 0;
        const needed_from = @atomicLoad(Lsn, &self.needed_from, .monotonic);
        const next_lsn = @atomicLoad(Lsn, &log.writer.next_lsn, .monotonic);
        assert(needed_from <= next_lsn);
        return next_lsn - needed_from;
    }

    /// The log goes on in a new segment, so that `advance` can delete all that is there now.
    pub fn cut_log(self: *Disk, io: Io, gpa: Allocator) Error!void {
        assert(!self.failed);
        assert(!self.has_held(io));
        const log = self.log.?;
        assert(log.writer.next_lsn > self.needed_from);
        self.note_failure(log.writer.start_segment(io)) catch |err| return map(err);
        try self.note_segment(io, gpa, log);
    }

    /// The page file gets room for `count` pages. A sync that failed before does not matter any
    /// more: the caller writes every page that it could have lost.
    pub fn begin_pages(self: *Disk, io: Io, count: u32) Error!void {
        assert(count >= 1);
        self.pages.sync_again();
        self.pages.ensure_page_count(io, count) catch |err| return map(err);
        assert(self.pages.page_count >= count);
    }

    pub fn write_page(self: *Disk, io: Io, id: u32, bytes: []const u8) Error!void {
        assert(id < self.pages.page_count);
        assert(bytes.len == self.pages.page_size);
        self.pages.write_image(io, @fromBackingInt(id), bytes) catch |err| return map(err);
    }

    /// Every page that was written is durable, and readers may look for it in the page file.
    pub fn sync_pages(self: *Disk, io: Io) Error!void {
        assert(self.page_end <= self.pages.page_count);
        self.pages.sync_writes(io) catch |err| return map(err);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        self.page_end = self.pages.page_count;
    }

    /// The log is needed only from `lsn` on, where a frame starts or the log ends: every version
    /// before is in the page file, durable. Page 0 says so, then the segments before it go. The one
    /// with `lsn` in it stays.
    pub fn advance(self: *Disk, io: Io, lsn: Lsn) Error!void {
        assert(lsn >= self.needed_from);
        const log = self.log.?;
        assert(lsn <= @atomicLoad(Lsn, &log.writer.next_lsn, .monotonic));
        self.pages.set_wal_lsn(io, lsn) catch |err| return map(err);
        self.pages.sync(io) catch |err| return map(err);
        @atomicStore(Lsn, &self.needed_from, lsn, .monotonic);
        self.forget(io, lsn);
        _ = log.reclaim.below(io, lsn) catch |err| return map(err);
    }

    fn forget(self: *Disk, io: Io, needed_from: ?Lsn) void {
        if (needed_from) |lsn| assert(lsn >= frame.lsn_first);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);

        self.files.forget(io, needed_from);
    }

    /// Makes an end of the log: the page file has every version, durable. Also the way out when
    /// `failed`. After an error `failed` is true, and calling it again is right.
    pub fn retire(self: *Disk, io: Io, gpa: Allocator) Error!void {
        const log = self.log orelse return;
        assert(!self.has_held(io));
        errdefer self.failed = true;
        const start_lsn = @max(log.writer.next_lsn + 1, self.pages.log_start_lsn);
        try self.detach(io, start_lsn);
        self.forget(io, null);
        const dir = log.dir;
        {
            self.log_use.lockUncancelable(io);
            defer self.log_use.unlock(io);
            log.writer.deinit(io, gpa);
            gpa.destroy(log);
            self.log = null;
        }
        self.failed = false;
        self.is_behind = false;
        self.delete_log(io, dir);
        self.check_invariants();
    }

    /// Page 0 says that no log is needed, durably, and that the next one begins at `start_lsn`.
    pub fn detach(self: *Disk, io: Io, start_lsn: Lsn) Error!void {
        assert(start_lsn > self.pages.wal_lsn);
        assert(start_lsn < frame.lsn_limit);
        self.pages.sync_again(); // Only page 0 has been written since the pages were synced.
        self.is_page0_sure = false;
        self.pages.detach_log(io, start_lsn) catch |err| return map(err);
        self.pages.sync(io) catch |err| return map(err);
        self.is_page0_sure = true;
    }

    /// Deletes a log that page 0 does not name any more, and closes `dir`. If that fails, the next
    /// `start_log` does it.
    pub fn delete_log(self: *Disk, io: Io, dir: Io.Dir) void {
        assert(self.pages.wal_lsn == 0);
        assert(self.log == null);
        log_dir.delete_segments(io, dir) catch {};
        dir.close(io);
        self.parent.deleteDir(io, self.log_name) catch {};
    }

    /// Closes everything as it is. A log that is still there is replayed by the next `open`.
    pub fn close(self: *Disk, io: Io, gpa: Allocator) void {
        assert(self.log_name.len > log_dir.suffix.len);
        self.files.forget(io, null);
        self.files.deinit(io, gpa);
        self.held.deinit(gpa);
        if (self.log) |log| {
            log.writer.deinit(io, gpa);
            log.dir.close(io);
            gpa.destroy(log);
        }
        gpa.free(self.log_name);
        self.pages.close(io);
        self.* = undefined;
    }
};
