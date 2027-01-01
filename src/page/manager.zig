//! Page manager (ADR-0002 §5, §7): owns one `file.File` of fixed-size, checksummed pages, moves
//! whole pages between a caller buffer and the file, and hands out page ids through the trunk
//! freelist: `allocate` pops (or grows the file, bounded by `Options.page_count_max`), `free`
//! pushes (`free_at` also stamps the trunks it writes with a caller lsn, ADR-0004 rule B),
//! `ensure_page_count` grows the file without touching the freelist (WAL redo of a page
//! the file does not have yet), `set_wal_lsn` records the checkpoint LSN in page 0 (ADR-0003
//! section 10), `sync` makes completed writes durable per the file's `SyncPolicy`.
//!
//! Growth (ADR-0002 section 7): `allocate` and `ensure_page_count` change the file's length and
//! `page_count` in memory only. Page 0 may name a page only once the length that covers it is
//! durable, because nothing orders two unsynced changes: a power cut that kept a new count and
//! lost the new length left a file that `open` refuses. So page 0 carries `count_synced`, the
//! count of the last sync, and `sync` publishes a count that grew. A crash before that leaves
//! the old count and a longer file, which is legal: WAL redo grows the count again.
//!
//! Invariants: page 0 holds the file header and is owned by the manager (callers address pages
//! `1 ..< page_count`); `page_size` is a valid power of two and equals the file header's; the
//! file is at least `page_count * page_size` bytes and exclusively locked from `create`/`open`
//! until `close`; every page write stamps the id-seeded CRC32C, every read verifies it.
//! Allocation: none. `create`, `open`, `allocate` and `free` use `page_size_max` stack scratch
//! buffers, so no method allocates and none stores an allocator. The file handle is a leaf value
//! and `io` is passed per call (ADR-0001). `read`/`write` never sync; durability is the
//! caller's call.
//! Freelist updates are issued trunk first, then page 0; a crash between them then leaks a page
//! rather than corrupting the list, but only if the OS persisted the writes in that order, which
//! nothing promises before a sync. The one order that is enforced: a page is named by a trunk or
//! by `freelist_head` only when page 0 on disk covers it (`cover`). A list torn by a power cut
//! is found and rebuilt when the database opens (`freelist_repair.zig`, ADR-0002 section 7).
//! A failed sync latches (`sync_failed`): the kernel may have dropped the writes, so a later
//! sync that succeeds would prove nothing, and `count_synced` must not move.
//! In-memory state changes only after every write of an operation succeeded.
//! Errors: bad bytes on disk are typed (`Corrupted`, `ChecksumMismatch`, `Unwritten`,
//! `TornWrite`); wrong ids, buffer lengths or options are caller contract violations (asserted).

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const file = @import("../file/file.zig");
const header = @import("header.zig");
const freelist = @import("freelist.zig");
const Id = header.Id;

pub const Options = struct {
    /// A power of two in `[header.page_size_min, header.page_size_max]`.
    page_size: u32,
    /// Growth limit in pages, including page 0 (enforced by `allocate`).
    page_count_max: u32,
    sync_policy: file.SyncPolicy,
};

pub const CreateError = file.OpenError || file.WriteError || file.SyncError ||
    file.TryLockError || file.LengthError || error{AlreadyExists};
pub const OpenError = file.OpenError || file.ReadError || file.TryLockError ||
    file.LengthError || error{ Corrupted, ChecksumMismatch };
pub const ReadError = file.ReadError || header.DecodeError || error{TornWrite};
pub const WriteError = file.WriteError;
pub const GrowError = file.PreallocateError;
pub const AllocateError = file.ReadError || file.WriteError || file.PreallocateError ||
    SyncError || error{ Corrupted, ChecksumMismatch, TornWrite };
pub const FreeError = file.ReadError || file.WriteError || SyncError ||
    error{ Corrupted, ChecksumMismatch, TornWrite };
pub const SyncError = file.SyncError || file.WriteError;
const TrunkReadError = file.ReadError || error{Corrupted};

pub const PageManager = struct {
    file: file.File,
    page_size: u32,
    /// Pages of the file, page 0 included; page 0 on disk may name fewer (`count_published`).
    page_count: u32,
    /// Pages whose place in the file a sync made durable: the most that page 0 may name.
    count_synced: u32,
    /// The count page 0 carries, durable once `sync` returned; at most `count_synced`.
    count_published: u32,
    freelist_head: ?Id,
    wal_lsn: u64,
    /// Where the next log begins, for a file that keeps none between two uses (ADR-0006); else 0.
    log_start_lsn: u64,
    page_count_max: u32,
    /// A sync failed: every later one fails too, and `count_synced` stays.
    sync_failed: bool,
    /// The free list is torn and could not be rebuilt: `allocate` and `free` are `Corrupted`,
    /// because any page they name may be in use. Set by whoever ran `freelist_repair.check`.
    freelist_damaged: bool,

    /// Creates a new file holding only page 0, synced per `options.sync_policy`, and locks it
    /// exclusively. A file that already has bytes is `AlreadyExists` and left untouched.
    /// Preconditions: `options.page_size` valid, `options.page_count_max >= 1`, `sub_path`
    /// non-empty. On error nothing stays open or locked.
    pub fn create(
        target: *PageManager,
        io: Io,
        dir: Io.Dir,
        sub_path: []const u8,
        options: Options,
    ) CreateError!void {
        try create_unfinished(target, io, dir, sub_path, options, 0);
        assert(target.wal_lsn == 0);
        assert(target.page_count == 1);
    }

    /// `create`, with a page 0 that names a log from the start: a file whose pages come from
    /// somewhere else, and which is not complete before `detach_log`. 0 for none.
    pub fn create_unfinished(
        target: *PageManager,
        io: Io,
        dir: Io.Dir,
        sub_path: []const u8,
        options: Options,
        wal_lsn: u64,
    ) CreateError!void {
        assert(header.page_size_valid(options.page_size));
        assert(options.page_count_max >= 1);
        const handle = try file.File.open(io, dir, sub_path, .{
            .create = true,
            .sync_policy = options.sync_policy,
        });
        errdefer handle.close(io);

        try handle.tryLock(io, .exclusive);
        errdefer handle.unlock(io);

        if (try handle.length(io) != 0) return error.AlreadyExists;
        try create_in(target, io, handle, options, wal_lsn);
        assert(target.wal_lsn == wal_lsn);
        assert(target.page_count == 1);
    }

    /// `create_unfinished` in a file that the caller has opened, emptied and locked exclusively.
    /// `close` closes it; after an error, that is for the caller.
    pub fn create_in(
        target: *PageManager,
        io: Io,
        handle: file.File,
        options: Options,
        wal_lsn: u64,
    ) CreateError!void {
        assert(header.page_size_valid(options.page_size));
        assert(options.page_count_max >= 1);
        var scratch: [header.page_size_max]u8 = @splat(0);
        const page = scratch[0..options.page_size];
        const file_header: header.FileHeader = .{
            .page_size = options.page_size,
            .page_count = 1,
            .freelist_head = null,
            .wal_lsn = wal_lsn,
        };
        header.encode_file_header(page, file_header);
        try handle.writeAtAll(io, page, 0);
        try handle.sync(io);
        target.* = .{
            .file = handle,
            .page_size = options.page_size,
            .page_count = 1,
            .count_synced = 1,
            .count_published = 1,
            .freelist_head = null,
            .wal_lsn = wal_lsn,
            .log_start_lsn = 0,
            .page_count_max = options.page_count_max,
            .sync_failed = false,
            .freelist_damaged = false,
        };
        assert(target.page_size == options.page_size);
        assert(target.freelist_head == null);
    }

    /// Opens an existing file per ADR-0002 §5: lock, peek the page size from the first 512
    /// bytes, require it to equal `options.page_size`, decode page 0 in full, and require the
    /// file to cover `page_count` pages (a longer file is allowed). Every violation, including
    /// a file too short to hold page 0, is `Corrupted`; a bad page-0 checksum is
    /// `ChecksumMismatch`; a locked file is `WouldBlock`. Preconditions as for `create`.
    pub fn open(
        target: *PageManager,
        io: Io,
        dir: Io.Dir,
        sub_path: []const u8,
        options: Options,
    ) OpenError!void {
        assert(header.page_size_valid(options.page_size));
        assert(options.page_count_max >= 1);
        const handle = try file.File.open(io, dir, sub_path, .{
            .sync_policy = options.sync_policy,
        });
        errdefer handle.close(io);

        try handle.tryLock(io, .exclusive);
        errdefer handle.unlock(io);

        const file_header = try open_file_header(io, handle, options.page_size);
        const length = try handle.length(io);
        if (length < @as(u64, file_header.page_count) * file_header.page_size) {
            return error.Corrupted;
        }
        target.* = .{
            .file = handle,
            .page_size = file_header.page_size,
            .page_count = file_header.page_count,
            .count_synced = file_header.page_count,
            .count_published = file_header.page_count,
            .freelist_head = file_header.freelist_head,
            .wal_lsn = file_header.wal_lsn,
            .log_start_lsn = file_header.log_start_lsn,
            .page_count_max = options.page_count_max,
            .sync_failed = false,
            .freelist_damaged = false,
        };
        assert(target.page_size == options.page_size);
        assert(target.page_count >= 1);
    }

    /// Unlocks and closes the file; the manager is invalid afterwards. Syncs only when page 0
    /// does not name every page yet, so that a clean close loses no page. Best effort: when that
    /// fails, page 0 keeps the older count, as after a crash.
    pub fn close(self: *PageManager, io: Io) void {
        assert(self.page_count >= 1);
        assert(header.page_size_valid(self.page_size));
        if (self.count_published < self.page_count) {
            if (self.sync(io)) |_| {} else |_| {}
        }
        self.file.unlock(io);
        self.file.close(io);
    }

    /// Reads page `id` into `buf` and verifies it. `TornWrite` when the file ends inside the
    /// page; `Unwritten`, `Corrupted` and `ChecksumMismatch` come from the header decode.
    /// Preconditions: `buf.len == page_size` and `0 < id < page_count`. `buf` is unspecified
    /// after an error.
    pub fn read(self: *PageManager, io: Io, id: Id, buf: []u8) ReadError!header.Header {
        assert(buf.len == self.page_size);
        assert(@backingInt(id) >= 1);
        assert(@backingInt(id) < self.page_count);
        self.file.readAtAll(io, buf, self.page_offset(id)) catch |err| switch (err) {
            error.UnexpectedEof => return error.TornWrite,
            else => |other| return other,
        };
        return header.decode(buf, id);
    }

    /// Stamps `page_header` and the checksum into `buf`'s first 24 bytes (payload untouched)
    /// and writes the whole page. Same preconditions as `read`; `page_header.page_type` must
    /// be legal at `id` (see `header.encode`).
    pub fn write(
        self: *PageManager,
        io: Io,
        id: Id,
        buf: []u8,
        page_header: header.Header,
    ) WriteError!void {
        assert(buf.len == self.page_size);
        assert(@backingInt(id) >= 1);
        assert(@backingInt(id) < self.page_count);
        header.encode(buf, id, page_header);
        try self.file.writeAtAll(io, buf, self.page_offset(id));
    }

    /// Writes a page whose header and checksum are stamped already, as it is: one that comes from
    /// the log. Preconditions as for `write`; `page` must decode as page `id`.
    pub fn write_image(self: *PageManager, io: Io, id: Id, page: []const u8) WriteError!void {
        assert(page.len == self.page_size);
        assert(@backingInt(id) >= 1);
        assert(@backingInt(id) < self.page_count);
        assert(header.type_valid(id, @backingInt(header.peek(page).page_type)));
        try self.file.writeAtAll(io, page, self.page_offset(id));
    }

    /// Returns an id no live page uses: the most recently freed page, or a new page at the end
    /// of the file, which page 0 names after the next `sync`. A reused page still holds its old
    /// bytes (a trunk image at most) until the caller writes it; a grown page reads as
    /// `Unwritten`. Growth past `page_count_max` is
    /// `NoSpaceLeft`; a freelist that names a page outside the file, or whose head trunk is
    /// unwritten or malformed, is `Corrupted`. On error the manager is unchanged.
    pub fn allocate(self: *PageManager, io: Io) AllocateError!Id {
        assert(self.page_count >= 1);
        assert(header.page_size_valid(self.page_size));
        if (self.freelist_damaged) return error.Corrupted;
        var head_buf: [header.page_size_max]u8 = @splat(0);
        const head_page = self.head_slice(&head_buf);
        if (head_page) |page| try self.read_trunk_raw(io, self.freelist_head.?, page);
        const popped = freelist.allocate(self.freelist_head, head_page, self.wal_lsn) catch |err| {
            return trunk_error(err);
        };

        const id = popped.id orelse return self.allocate_grow(io);
        if (@backingInt(id) >= self.page_count) return error.Corrupted;
        if (popped.head) |next| {
            if (@backingInt(next) >= self.page_count) return error.Corrupted;
        }
        if (popped.head) |next| try self.cover(io, next);
        if (popped.head_dirty) try self.write_raw(io, self.freelist_head.?, head_page.?);
        if (popped.head != self.freelist_head) {
            try self.write_file_header(io, &head_buf, popped.head);
        }
        self.freelist_head = popped.head;
        assert(@backingInt(id) >= 1);
        assert(@backingInt(id) < self.page_count);
        return id;
    }

    /// Returns page `id` to the freelist. The page's contents are dead from here on. Preconditions:
    /// `0 < id < page_count`; the page is live (not already free: a double free of the head or
    /// of a page in the head trunk is asserted, one deeper in the list is not detectable here).
    /// Never needs new space. Syncs first when page 0 does not name `id` yet. Errors: the head
    /// trunk is unwritten or malformed (`Corrupted`, `ChecksumMismatch`). On error the manager
    /// is unchanged.
    pub fn free(self: *PageManager, io: Io, id: Id) FreeError!void {
        assert(@backingInt(id) >= 1);
        assert(@backingInt(id) < self.page_count);
        return self.free_at(io, id, 0); // `max(wal_lsn, 0)` is `wal_lsn`: the plain free.
    }

    /// `free`, but every trunk page it writes carries `max(wal_lsn, lsn)` as its header lsn.
    /// WAL redo skips a page whose lsn is not below the frame's, so a trunk stamped at or past
    /// the durable lsn outranks every older image of that page (ADR-0004 rule B, path (c)).
    /// A `lsn` at or below `wal_lsn` is exactly `free`. Same preconditions, errors and
    /// on-error guarantee as `free`.
    pub fn free_at(self: *PageManager, io: Io, id: Id, lsn: u64) FreeError!void {
        assert(@backingInt(id) >= 1);
        assert(@backingInt(id) < self.page_count);
        if (self.freelist_damaged) return error.Corrupted;
        const stamp = @max(self.wal_lsn, lsn);
        assert(stamp >= self.wal_lsn);
        try self.cover(io, id);
        var head_buf: [header.page_size_max]u8 = @splat(0);
        var freed_buf: [header.page_size_max]u8 = @splat(0);
        const head_page = self.head_slice(&head_buf);
        if (head_page) |page| try self.read_trunk_raw(io, self.freelist_head.?, page);
        const freed_page = freed_buf[0..self.page_size];
        const released = freelist.free(
            self.freelist_head,
            head_page,
            id,
            freed_page,
            stamp,
        ) catch |err| return trunk_error(err);

        switch (released.written) {
            .head_page => try self.write_raw(io, self.freelist_head.?, head_page.?),
            .freed_page => try self.write_raw(io, id, freed_page),
        }
        if (released.head != self.freelist_head) {
            try self.write_file_header(io, &freed_buf, released.head);
        }
        self.freelist_head = released.head;
        assert(self.freelist_head != null);
    }

    /// Grows the file so that `page_count >= count`, leaving the freelist alone (unlike
    /// `allocate`, which reuses freed pages first). For redo, which must write a page id the
    /// file does not have yet. The new pages read as `Unwritten` and belong to nobody, so they
    /// are not on the freelist: a caller that ends up not using one leaks it. A `count` at or
    /// below `page_count` changes nothing. Growth past `page_count_max` is `NoSpaceLeft`. Page 0
    /// names the new pages after the next `sync`. On error `page_count` is unchanged, but the
    /// file may already be longer (the reserved space is not given back).
    /// Precondition: `count >= 1`.
    pub fn ensure_page_count(self: *PageManager, io: Io, count: u32) GrowError!void {
        assert(count >= 1);
        assert(self.page_count >= 1);
        if (count <= self.page_count) return;
        if (count > self.page_count_max) return error.NoSpaceLeft;
        try self.file.preallocate(io, @as(u64, count) * self.page_size);
        self.page_count = count;
        assert(self.page_count >= 2);
        assert(self.page_count <= self.page_count_max);
    }

    /// Rewrites page 0 (checksum included) with `file_header.wal_lsn = lsn`: the LSN of the
    /// checkpoint frame recovery starts from (ADR-0003 section 10), 0 for none. The write is
    /// not synced: the caller's `sync` makes it durable, and a crash before that leaves the old
    /// value, which is a valid (older) start. Page 0 is one write: only a 512 B sector write is
    /// atomic (ADR-0002 section 6), but old and new images differ only in the first 512 B, so
    /// with atomic sectors a crash leaves exactly one of them; otherwise open sees
    /// `ChecksumMismatch` (ADR-0003 open question 6). `lsn` equal to the current value rewrites
    /// page 0 unchanged. Precondition: `lsn >= wal_lsn` (the durable start never moves back; a
    /// caller contract, asserted). On error `wal_lsn` is unchanged in memory, page 0 may be torn.
    pub fn set_wal_lsn(self: *PageManager, io: Io, lsn: u64) WriteError!void {
        assert(lsn >= self.wal_lsn);
        assert(self.page_count >= 1);
        var scratch: [header.page_size_max]u8 = @splat(0);
        const previous = self.wal_lsn;
        self.wal_lsn = lsn; // `write_file_header` reads it; restored on error.
        errdefer self.wal_lsn = previous;

        try self.write_file_header(io, &scratch, self.freelist_head);
        assert(self.wal_lsn == lsn);
        assert(self.wal_lsn >= previous);
    }

    /// Page 0 names no checkpoint any more (`wal_lsn` 0): the file has all that its log had, so the
    /// log can go once the caller's `sync` returned. The next log begins at `start_lsn`, which lies
    /// past every LSN of this one, so no page has a newer one (ADR-0006 section 3). One write, with
    /// the atomicity of `set_wal_lsn`. On error nothing changed in memory.
    pub fn detach_log(self: *PageManager, io: Io, start_lsn: u64) WriteError!void {
        assert(start_lsn > self.wal_lsn);
        assert(start_lsn >= self.log_start_lsn);
        var scratch: [header.page_size_max]u8 = @splat(0);
        const previous = .{ self.wal_lsn, self.log_start_lsn };
        self.wal_lsn = 0; // `write_file_header` reads both; restored on error.
        self.log_start_lsn = start_lsn;
        errdefer self.wal_lsn, self.log_start_lsn = previous;

        try self.write_file_header(io, &scratch, self.freelist_head);
        assert(self.wal_lsn == 0);
    }

    /// Lets the syncs of this file succeed again after one has failed. Only for a caller that
    /// writes every page once more that it has written since the last sync that succeeded.
    pub fn sync_again(self: *PageManager) void {
        assert(self.count_published <= self.count_synced);
        assert(self.count_synced <= self.page_count);
        self.sync_failed = false;
    }

    /// Makes every completed write durable per the file's `SyncPolicy` (a no-op for `.none`),
    /// then page 0 name every page: one file sync, and a page 0 write and a second sync when the
    /// file grew since page 0 was last written. A failed sync is never retried: every later one
    /// fails with `InputOutput`.
    pub fn sync(self: *PageManager, io: Io) SyncError!void {
        assert(self.page_count >= 1);
        assert(header.page_size_valid(self.page_size));
        try self.sync_writes(io);
        if (self.count_published == self.page_count) return;
        var scratch: [header.page_size_max]u8 = @splat(0);
        try self.write_file_header(io, &scratch, self.freelist_head);
        try self.sync_writes(io);
        assert(self.count_published == self.page_count);
    }

    /// The first half of `sync`: every completed write is durable, but page 0 may name fewer
    /// pages than the file has. Enough when WAL redo would grow the count again.
    pub fn sync_writes(self: *PageManager, io: Io) SyncError!void {
        assert(self.count_published <= self.count_synced);
        assert(self.count_synced <= self.page_count);
        if (self.sync_failed) return error.InputOutput;
        self.file.sync(io) catch |err| {
            if (err != error.Canceled) self.sync_failed = true; // Canceled says nothing.
            return err;
        };
        self.count_synced = self.page_count;
    }

    /// Makes `head` the free list, once every trunk written for it is durable, and page 0 with
    /// it. For `freelist_repair.rebuild`; the old list is forgotten, not freed.
    pub fn replace_freelist(self: *PageManager, io: Io, head: ?Id) SyncError!void {
        assert(!self.freelist_damaged);
        assert(self.page_count >= 1);
        try self.sync(io); // Also names every page of the file, `head` included.
        var scratch: [header.page_size_max]u8 = @splat(0);
        try self.write_file_header(io, &scratch, head);
        self.freelist_head = head;
        try self.sync(io);
    }

    /// Page 0 on disk names page `id` when this returns, so that the free list may.
    fn cover(self: *PageManager, io: Io, id: Id) SyncError!void {
        assert(@backingInt(id) >= 1);
        assert(@backingInt(id) < self.page_count);
        if (@backingInt(id) < self.count_published) return;
        try self.sync(io);
        assert(@backingInt(id) < self.count_published);
    }

    fn head_slice(self: *const PageManager, buf: *[header.page_size_max]u8) ?[]u8 {
        assert(header.page_size_valid(self.page_size));
        assert((self.freelist_head == null) or (self.page_count >= 2));
        return if (self.freelist_head != null) buf[0..self.page_size] else null;
    }

    /// Grows the file by one page; `sync` names it in page 0.
    fn allocate_grow(self: *PageManager, io: Io) AllocateError!Id {
        assert(self.freelist_head == null);
        assert(self.page_count >= 1);
        if (self.page_count >= self.page_count_max) return error.NoSpaceLeft;
        const new_count = self.page_count + 1;
        assert(new_count <= self.page_count_max);
        try self.file.preallocate(io, @as(u64, new_count) * self.page_size);
        const id: Id = @fromBackingInt(self.page_count);
        self.page_count = new_count;
        assert(@backingInt(id) == self.page_count - 1);
        return id;
    }

    /// Reads the head trunk's raw bytes; decoding is `freelist`'s, so the checksum is verified
    /// once. A head outside the file or a short read is corruption of the list.
    fn read_trunk_raw(self: *PageManager, io: Io, head: Id, page: []u8) TrunkReadError!void {
        assert(page.len == self.page_size);
        assert(@backingInt(head) >= 1);
        if (@backingInt(head) >= self.page_count) return error.Corrupted;
        self.file.readAtAll(io, page, self.page_offset(head)) catch |err| switch (err) {
            error.UnexpectedEof => return error.Corrupted,
            else => |other| return other,
        };
    }

    fn write_raw(self: *PageManager, io: Io, id: Id, page: []const u8) file.WriteError!void {
        assert(page.len == self.page_size);
        assert(@backingInt(id) >= 1);
        try self.file.writeAtAll(io, page, self.page_offset(id));
    }

    /// Writes page 0 using the first `page_size` bytes of `scratch` (overwritten entirely). It
    /// names the pages the last sync covered, never more.
    fn write_file_header(
        self: *PageManager,
        io: Io,
        scratch: *[header.page_size_max]u8,
        freelist_head: ?Id,
    ) file.WriteError!void {
        assert(self.count_published <= self.count_synced);
        assert(self.count_synced <= self.page_count);
        if (freelist_head) |head| assert(@backingInt(head) < self.count_synced);
        const page = scratch[0..self.page_size];
        header.encode_file_header(page, .{
            .page_size = self.page_size,
            .page_count = self.count_synced,
            .freelist_head = freelist_head,
            .wal_lsn = self.wal_lsn,
            .log_start_lsn = self.log_start_lsn,
        });
        try self.file.writeAtAll(io, page, 0);
        self.count_published = self.count_synced;
    }

    fn page_offset(self: *const PageManager, id: Id) u64 {
        assert(@backingInt(id) < self.page_count);
        assert(header.page_size_valid(self.page_size));
        return @as(u64, self.page_size) * @backingInt(id);
    }
};

/// A head trunk that fails its decode: an unwritten page cannot be a trunk, so it is corrupt.
fn trunk_error(err: header.DecodeError) error{ Corrupted, ChecksumMismatch } {
    return switch (err) {
        error.Unwritten, error.Corrupted => error.Corrupted,
        error.ChecksumMismatch => error.ChecksumMismatch,
    };
}

/// Open steps 1-3: read the 512-byte prefix, check the page size it claims, then read and
/// decode all of page 0. A short file is `Corrupted` (not a strata file), never `UnexpectedEof`.
fn open_file_header(io: Io, handle: file.File, page_size: u32) OpenError!header.FileHeader {
    assert(header.page_size_valid(page_size));
    assert(page_size >= header.page_size_min);
    var scratch: [header.page_size_max]u8 = @splat(0);
    const prefix = scratch[0..header.page_size_min];
    handle.readAtAll(io, prefix, 0) catch |err| switch (err) {
        error.UnexpectedEof => return error.Corrupted,
        else => |other| return other,
    };
    const claimed = header.peek_page_size(prefix) catch |err| switch (err) {
        error.Unwritten, error.Corrupted, error.ChecksumMismatch => return error.Corrupted,
    };
    if (claimed != page_size) return error.Corrupted;

    const page = scratch[0..claimed];
    handle.readAtAll(io, page, 0) catch |err| switch (err) {
        error.UnexpectedEof => return error.Corrupted,
        else => |other| return other,
    };
    return header.decode_file_header(page) catch |err| switch (err) {
        error.Unwritten, error.Corrupted => return error.Corrupted,
        error.ChecksumMismatch => return error.ChecksumMismatch,
    };
}

test {
    _ = @import("manager_test.zig"); // Contract tests live in their own files (800-line limit).
    _ = @import("manager_alloc_test.zig");
    _ = @import("manager_grow_test.zig");
    _ = @import("manager_wal_lsn_test.zig");
    _ = @import("manager_free_at_test.zig");
    _ = @import("freelist_lsn_test.zig");
    _ = @import("manager_sync_test.zig");
}
