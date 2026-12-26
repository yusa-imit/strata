//! WAL reader (ADR-0003 sections 1, 5 and 8): lists a log directory, checks that its segments
//! are contiguous and that their first LSNs fit together, then hands out the frames of all
//! segments in order, one `next` call at a time.
//!
//! Invariants: the live segments are the files named for a segment (`segment.parse_name`),
//! sorted by index; they have no index hole (a log may start above index 1 after reclaim) and
//! their header first LSNs strictly increase, each one inside the bytes of the segment before
//! it; the exact rule, `first_lsn == end LSN of the previous frames`, is checked when `next`
//! crosses the boundary, because a zero tail (section 8) hides the end until then. `Unwritten`
//! or `TornWrite` is legal only for the newest segment (highest index), which is then absent:
//! the log ends at its predecessor, or is empty if that is segment 1. `next` returns `null`
//! only at a clean end: the end of the newest segment's frames, or zeros up to its end. A bad
//! frame is `TornWrite` iff it is in the newest segment, is not intact (`frame.intact`) and no
//! intact frame that proves it was durable starts at any later offset of that segment (the
//! look-ahead); the only error a recovery may truncate on. Which frames prove that is
//! `Options.tail_rule`: any, or only a `commit` or `checkpoint` frame and the frame right behind
//! a damaged one of those. Otherwise a bad frame is `ChecksumMismatch` if the checksum failed,
//! else `Corrupted`. Every LSN handed to `frame.decode` is range-checked first, so corrupt
//! headers are typed errors, never assertion failures. After an error `next` must not be called
//! again.
//! Allocation: `open` allocates once, from the `gpa` it is given: one `frame_bytes_max` frame
//! buffer, one `read_window_size` read-ahead window and `segments_max` 16 byte directory
//! entries. `next`, `position` and the look-ahead allocate nothing (the look-ahead uses a
//! 64 KiB stack window), and no allocator is stored: `deinit` takes the same `gpa` back.
//! `io` is passed per call (ADR-0001).
//! Cost sketch: `open` is one directory scan plus one open, lock, stat and 24 byte read per
//! segment, the segments closed again but the first, so it is linear in `segments_max` and does
//! not read frames. `next` is one CRC per frame and, amortised, one positional read per
//! `read_window_size` bytes: a regular frame (a whole header that is not all zero, a legal `len`
//! that fits in the segment and in the window) is served from the read-ahead window; when a
//! frame is not wholly inside it, the unconsumed tail moves to the window start and one read
//! fills the window up to `min(bytes left, read_window_size)`, so no byte is read twice and none
//! beyond the segment end. A regular frame larger than the window is the window bytes plus one
//! read of the rest. Any irregular header (all zero, `len` beyond `payload_bytes_max` or past
//! the segment end, or cut short) takes the slow path: the 17 byte header, then up to
//! `frame_bytes_max` bytes, so the zero-tail and torn-tail checks see the whole window.
//! Only a failure in the newest segment runs the look-ahead, at most once: a pass over the
//! rest of that segment, at most `segment_bytes_limit` bytes, whose CRC runs only on LSN
//! matches.
//! Locking: the reader holds the exclusive lock (`Segment.open`) of the segment it reads, from
//! `open` until the end of the log, an error (which releases it at once) or `deinit`, so a
//! second reader or a writer on that segment fails with `WouldBlock` meanwhile. The lock is per
//! segment: crossing a boundary locks the next segment before it releases the previous one, so
//! there is no gap, but the segments after the current one are not locked until reached.
//! Borrowing: a returned `Frame.payload` points into the reader's frame buffer or read-ahead window
//! and is valid only until the next call of `next`. Not thread-safe.
//! Not here: seeking to a checkpoint's `from_lsn` and truncating a torn tail belong to recovery
//! (plan 004, item 7); `position` tells it where the log ended.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const file = @import("../file/file.zig");
const frame = @import("frame.zig");
const segment = @import("segment.zig");

pub const Lsn = frame.Lsn;

/// Where the cursor stands: the segment and byte offset of the next frame, and its LSN. An
/// empty log (no readable segment) is `{0, 0, 0}`. After a clean end this is where a writer
/// appends next (item 5).
pub const Position = struct { segment_index: u32, offset: u64, lsn: Lsn };

const IoError = file.OpenError || file.TryLockError || file.LengthError ||
    Io.File.ReadPositionalError;
/// What a segment header or a frame says about the bytes on disk, apart from a torn tail.
pub const FormatError = error{ ChecksumMismatch, Corrupted };
const EnterError = IoError || FormatError;
pub const OpenError = EnterError || Allocator.Error || Io.Dir.Iterator.Error ||
    error{SegmentLimit};
pub const NextError = EnterError || error{TornWrite};

/// Directory entries a scan may visit: a directory with more is not a WAL directory.
const dir_entries_max: u32 = 1 << 20;
/// The look-ahead reads the rest of the newest segment through a window of this size; windows
/// overlap by `frame_header_size - 1` bytes so a header at a window's end is seen whole.
const window_size: u32 = 65536;
const window_overlap: u32 = frame.frame_header_size - 1;
const window_stride: u32 = window_size - window_overlap;
const windows_max: u32 = @intCast(@divFloor(segment.segment_bytes_limit, window_stride) + 2);
/// Sequential frames are served from a read-ahead window of this many bytes: one positional
/// read fills it, starting at the cursor, so a regular frame costs no read of its own.
pub const read_window_size: u32 = 65536;

comptime {
    assert(read_window_size >= frame.frame_header_size);
    assert(read_window_size <= frame.frame_bytes_max);
    assert(read_window_size == window_size); // One 64 KiB size for the window and the scan.
    assert(window_stride > 0);
    assert(window_size >= frame.frame_header_size);
    assert(@as(u64, windows_max) * window_stride >= segment.segment_bytes_limit);
    assert(frame.frame_bytes_max >= window_size); // The frame buffer doubles as scratch.
}

const Entry = struct { index: u32, first_lsn: Lsn };
const State = enum { reading, finished, failed };
const Probe = struct { first_lsn: Lsn, length: u64 };

fn entry_less(_: void, a: Entry, b: Entry) bool {
    assert(a.index != b.index); // File names are unique.
    return a.index < b.index;
}

/// Collects the indices of the segment files of `dir` into `entries`, sorted. `SegmentLimit`
/// when more than `options.segments_max` exist; `Corrupted` for a name with index 0.
fn list_segments(
    io: Io,
    dir: Io.Dir,
    entries: []Entry,
    options: segment.Options,
) (Io.Dir.Iterator.Error || error{ SegmentLimit, Corrupted })!u32 {
    assert(entries.len == options.segments_max);
    assert(options.segments_max >= 1);
    var count: u32 = 0;
    var it = dir.iterate();
    for (0..dir_entries_max) |_| {
        const entry = (try it.next(io)) orelse break;
        if (entry.name.len != segment.name_size) continue;
        const index = (try segment.parse_name(entry.name)) orelse continue;
        try segment.live_count_check(count + 1, options);
        entries[count] = .{ .index = index, .first_lsn = 0 };
        count += 1;
    } else return error.SegmentLimit; // Too many unrelated entries: not a WAL directory.
    assert(count <= entries.len);
    std.mem.sort(Entry, entries[0..count], {}, entry_less);
    return count;
}

/// Opens segment `index` just long enough to read its header and length.
fn probe(io: Io, dir: Io.Dir, index: u32, options: segment.Options) segment.OpenError!Probe {
    assert(index >= 1);
    assert(options.segments_max >= 1);
    const seg = try segment.Segment.open(io, dir, index, options);
    defer seg.close(io);

    const length = try seg.length(io);
    assert(length >= segment.segment_header_size); // `open` read a whole header.
    return .{ .first_lsn = seg.first_lsn, .length = length };
}

/// The next segment must start after the previous one and inside its bytes (it starts at the
/// end of the previous *frames*, which cannot lie beyond the previous file).
fn continuity_check(
    previous: Entry,
    previous_length: u64,
    upcoming_first: Lsn,
) error{Corrupted}!void {
    assert(previous_length >= segment.segment_header_size);
    assert(previous.first_lsn < frame.lsn_limit);
    if (upcoming_first <= previous.first_lsn) return error.Corrupted;
    const frame_bytes = previous_length - segment.segment_header_size;
    if (upcoming_first - previous.first_lsn > frame_bytes) return error.Corrupted;
}

/// Reads every header of the sorted `entries`, fills in their first LSNs and returns how many
/// are readable: all, or all but an `Unwritten`/`TornWrite` newest one. Index holes, first-LSN
/// discontinuities and unreadable non-newest headers are `Corrupted`.
fn validate(
    io: Io,
    dir: Io.Dir,
    entries: []Entry,
    options: segment.Options,
) (IoError || FormatError)!u32 {
    assert(entries.len <= options.segments_max);
    assert(options.segments_max >= 1);
    var previous_length: u64 = 0;
    for (entries, 0..) |*entry, i| {
        if (i > 0 and @as(u64, entries[i - 1].index) + 1 != entry.index) return error.Corrupted;
        const found = probe(io, dir, entry.index, options) catch |err| switch (err) {
            error.Unwritten, error.TornWrite => { // A segment that was being created.
                if (i + 1 != entries.len) return error.Corrupted;
                if (i == 0 and entry.index != 1) return error.Corrupted; // Predecessor missing.
                return @intCast(i);
            },
            else => |other| return other,
        };
        assert(found.first_lsn >= frame.lsn_first); // `decode_header` range-checked it.
        assert(found.first_lsn < frame.lsn_limit);
        if (i > 0) try continuity_check(entries[i - 1], previous_length, found.first_lsn);
        entry.first_lsn = found.first_lsn;
        previous_length = found.length;
    }
    return @intCast(entries.len);
}

/// Fills `buf` from `offset`; a file that ends first changed under us: `Corrupted`, never a
/// torn tail (truncating on a short read could cut committed frames).
fn read_exact(io: Io, seg: segment.Segment, buf: []u8, offset: u64) NextError!void {
    assert(offset <= segment.segment_bytes_limit);
    assert(buf.len <= frame.frame_bytes_max);
    seg.file.readAtAll(io, buf, offset) catch |err| switch (err) {
        error.UnexpectedEof => return error.Corrupted,
        else => |other| return other,
    };
}

/// The decode failure `err` as the error `next` reports; `torn` is the tail verdict.
fn decode_failure(err: frame.DecodeError, torn: bool) NextError {
    if (torn) return error.TornWrite;
    return switch (err) {
        error.ChecksumMismatch => error.ChecksumMismatch,
        error.TornWrite, error.Corrupted => error.Corrupted,
    };
}

/// Sequential reader over the segments of one log directory; see the file header.
pub const Reader = struct {
    dir: Io.Dir,
    options: segment.Options,
    /// Capacity `segments_max`; the first `file_count` are the segment files, sorted.
    entries: []Entry,
    file_count: u32,
    /// Segments with a readable header: `file_count`, or one less when the newest is absent.
    live_count: u32,
    buf: []u8,
    /// Read-ahead window: `win[0..win_len]` holds the bytes of `current` from `win_start`.
    win: []u8,
    win_start: u64,
    win_len: u32,
    current: ?segment.Segment,
    /// Index into `entries` of `current` (0 for an empty log).
    pos: u32,
    /// Byte offset of the next frame in `current`, and the file length when it was entered.
    offset: u64,
    length: u64,
    /// LSN of the frame at `offset`.
    lsn: Lsn,
    state: State,

    /// Scans `dir` (opened with iteration), validates all segment headers and positions the
    /// reader at the first frame. `SegmentLimit` when more than `options.segments_max`
    /// segments exist; `Corrupted`, `ChecksumMismatch` as in the file header; `WouldBlock`
    /// when another handle holds a segment. On error nothing stays open or allocated.
    /// Preconditions: `options.segments_max >= 1`; `dir` allows iteration.
    pub fn open(
        target: *Reader,
        io: Io,
        gpa: Allocator,
        dir: Io.Dir,
        options: segment.Options,
    ) OpenError!void {
        assert(options.segments_max >= 1);
        assert(frame.frame_bytes_max >= frame.frame_header_size);
        const buf = try gpa.alloc(u8, frame.frame_bytes_max);
        errdefer gpa.free(buf);

        const win = try gpa.alloc(u8, read_window_size);
        errdefer gpa.free(win);

        const entries = try gpa.alloc(Entry, options.segments_max);
        errdefer gpa.free(entries);

        const file_count = try list_segments(io, dir, entries, options);
        const live_count = try validate(io, dir, entries[0..file_count], options);
        target.* = .{
            .dir = dir,
            .options = options,
            .entries = entries,
            .file_count = file_count,
            .live_count = live_count,
            .buf = buf,
            .win = win,
            .win_start = 0,
            .win_len = 0,
            .current = null,
            .pos = 0,
            .offset = 0,
            .length = 0,
            .lsn = 0,
            .state = if (live_count == 0) .finished else .reading,
        };
        if (live_count > 0) try target.enter(io, 0);
        target.check_invariants();
        assert(live_count <= file_count);
    }

    /// Closes the open segment, if any, and frees what `open` allocated; `gpa` must be the
    /// allocator given to `open`. The reader is invalid afterwards.
    pub fn deinit(self: *Reader, io: Io, gpa: Allocator) void {
        assert(self.buf.len == frame.frame_bytes_max);
        assert(self.win.len == read_window_size);
        assert(self.entries.len >= 1);
        if (self.current) |seg| seg.close(io);
        gpa.free(self.win);
        gpa.free(self.buf);
        gpa.free(self.entries);
        self.* = undefined;
    }

    /// The next frame in LSN order, or `null` at a clean end of the log (sticky: every later
    /// call returns `null`). `TornWrite` means the newest segment ends in a torn frame at
    /// `position()`; `ChecksumMismatch` and `Corrupted` mean damage. The payload is valid until
    /// the next call. Precondition: no earlier call returned an error.
    pub fn next(self: *Reader, io: Io) NextError!?frame.Frame {
        assert(self.state != .failed);
        assert(self.live_count <= self.file_count);
        if (self.state == .finished) return null;
        errdefer self.fail(io);

        for (0..self.live_count) |_| {
            if (try self.read_frame(io)) |decoded| return decoded;
            if (!try self.cross(io)) return null;
        }
        // Proof: each pass either returns or moves to the next of `live_count` segments, and
        // the last segment cannot be crossed, so the loop returns before its last pass ends.
        unreachable;
    }

    /// Ends the reader after an error: releases the open segment (and its lock) at once, so
    /// a recovery that truncates or a writer that opens the directory is not blocked by it.
    fn fail(self: *Reader, io: Io) void {
        assert(self.state == .reading);
        assert(self.current != null);
        self.current.?.close(io);
        self.current = null;
        self.state = .failed;
    }

    /// Where the cursor is; see `Position`.
    pub fn position(self: *const Reader) Position {
        assert(self.offset <= self.length);
        assert(self.pos < @max(self.live_count, 1));
        if (self.live_count == 0) return .{ .segment_index = 0, .offset = 0, .lsn = 0 };
        return .{
            .segment_index = self.entries[self.pos].index,
            .offset = self.offset,
            .lsn = self.lsn,
        };
    }

    /// Asserts internal consistency: counts, buffer, cursor and state agree.
    pub fn check_invariants(self: *const Reader) void {
        assert(self.live_count <= self.file_count);
        assert(self.file_count <= self.entries.len);
        assert(self.file_count - self.live_count <= 1);
        assert(self.buf.len == frame.frame_bytes_max);
        assert(self.win.len == read_window_size);
        assert(self.win_len <= self.win.len);
        assert(self.win_start + self.win_len <= self.length);
        assert(self.offset <= self.length);
        assert(self.length <= segment.segment_bytes_limit);
        if (self.live_count == 0) assert(self.state == .finished);
        switch (self.state) {
            .reading => {
                assert(self.current != null);
                assert(self.pos < self.live_count);
                assert(self.offset >= segment.segment_header_size);
                assert(self.lsn >= frame.lsn_first);
            },
            .finished => assert(self.current == null),
            .failed => {
                assert(self.current == null); // `fail` released the lock.
                assert(self.pos < self.live_count);
            },
        }
    }

    /// True when `current` is the segment with the highest index: the only one a crash may
    /// have left torn.
    fn is_newest(self: *const Reader) bool {
        assert(self.pos < self.live_count);
        return self.pos + 1 == self.file_count;
    }

    /// Opens live segment `pos` and puts the cursor on its first frame. If a segment is already
    /// current it is closed only after the new one is open and locked, so the reader never
    /// lets go of the log between two segments; on error the old one stays current and open.
    fn enter(self: *Reader, io: Io, pos: u32) EnterError!void {
        assert(pos < self.live_count);
        assert((self.current == null) == (self.length == 0)); // Fresh from `open`, or crossing.
        const entry = self.entries[pos];
        const seg = segment.Segment.open(io, self.dir, entry.index, self.options) catch |err| {
            switch (err) {
                // Its header was whole at `open`: a change since is damage, not a crash.
                error.Unwritten, error.TornWrite => return error.Corrupted,
                else => |other| return other,
            }
        };
        errdefer seg.close(io);

        if (seg.first_lsn != entry.first_lsn) return error.Corrupted;
        const length = try seg.length(io);
        if (length < segment.segment_header_size) return error.Corrupted;
        if (length > segment.segment_bytes_limit) return error.Corrupted;
        const previous = self.current;
        self.current = seg;
        self.pos = pos;
        self.offset = segment.segment_header_size;
        self.length = length;
        self.lsn = entry.first_lsn;
        self.win_start = 0;
        self.win_len = 0; // The window belongs to the segment it was read from.
        if (previous) |old| old.close(io);
        assert(self.current != null);
    }

    /// Leaves the segment that is at its end: moves to the next one (true) after checking that
    /// it starts exactly where these frames ended, or ends the log (false).
    fn cross(self: *Reader, io: Io) EnterError!bool {
        assert(self.current != null);
        assert(self.pos < self.live_count);
        if (self.pos + 1 == self.live_count) {
            self.current.?.close(io);
            self.current = null;
            self.state = .finished;
            return false;
        }
        const upcoming = self.entries[self.pos + 1];
        if (upcoming.first_lsn != self.lsn) return error.Corrupted;
        try self.enter(io, self.pos + 1); // Locks the next segment, then releases this one.
        return true;
    }

    /// The frame at the cursor, or `null` when the current segment holds no more frames: its
    /// bytes end here, or are all zero from here (ADR-0003 section 8).
    fn read_frame(self: *Reader, io: Io) NextError!?frame.Frame {
        const seg = self.current.?;
        assert(self.offset <= self.length);
        const remaining = self.length - self.offset;
        if (remaining == 0) return null;

        const fast = try self.window_image(io, seg, remaining);
        const image = fast orelse (try self.slow_image(io, seg, remaining)) orelse return null;
        assert(image.len >= 1);
        if (self.lsn >= frame.lsn_limit) return error.Corrupted; // `decode` asserts the range.

        const decoded = frame.decode(image, self.lsn) catch |err| {
            const torn = try self.tail_is_torn(io, seg, image);
            return decode_failure(err, torn);
        };
        const total = frame.frame_header_size + @as(u32, @intCast(decoded.payload.len));
        assert(total <= image.len);
        self.offset += total;
        self.lsn += total;
        return decoded;
    }

    /// The bytes of the regular frame at the cursor, served from the read-ahead window (one
    /// positional read refills it, starting at the cursor, when the frame is not inside), or
    /// `null` when the header is irregular (cut short, all zero, `len` illegal or past the
    /// segment end) or the frame is larger than the window: `slow_image` then decides.
    fn window_image(self: *Reader, io: Io, seg: segment.Segment, remaining: u64) NextError!?[]u8 {
        assert(self.offset + remaining == self.length);
        assert(self.win_len <= self.win.len);
        if (remaining < frame.frame_header_size) return null;
        if (!self.window_covers(frame.frame_header_size)) try self.refill(io, seg, remaining);
        const at = self.offset - self.win_start;
        const head = self.win[at..][0..frame.frame_header_size];
        const total = Reader.regular_total(head, remaining) orelse return null;
        if (total > read_window_size) return try self.large_image(io, seg, total);
        if (!self.window_covers(total)) try self.refill(io, seg, remaining);
        assert(self.window_covers(total));
        return self.win[self.offset - self.win_start ..][0..total];
    }

    /// A regular frame of `total` bytes, larger than the window: the window bytes from the
    /// cursor are copied to the frame buffer and only the rest is read, so nothing is read twice.
    fn large_image(self: *Reader, io: Io, seg: segment.Segment, total: u32) NextError![]u8 {
        assert(total > read_window_size);
        assert(total <= frame.frame_bytes_max);
        assert(self.window_covers(frame.frame_header_size));
        const have: u32 = @intCast(self.win_start + self.win_len - self.offset);
        assert(have < total); // The window is smaller than the frame.
        const at = self.offset - self.win_start;
        @memcpy(self.buf[0..have], self.win[at..][0..have]);
        try read_exact(io, seg, self.buf[have..total], self.offset + have);
        return self.buf[0..total];
    }

    /// True when the window holds the `n` bytes from the cursor.
    fn window_covers(self: *const Reader, n: u32) bool {
        assert(n >= 1);
        assert(n <= read_window_size);
        if (self.offset < self.win_start) return false;
        return self.offset + n <= self.win_start + self.win_len;
    }

    /// Reads the window from the cursor: `min(remaining, read_window_size)` bytes. A file that
    /// ends early is `Corrupted` (`read_exact`).
    fn refill(self: *Reader, io: Io, seg: segment.Segment, remaining: u64) NextError!void {
        assert(remaining >= frame.frame_header_size);
        assert(self.offset + remaining == self.length);
        const n: u32 = @intCast(@min(remaining, read_window_size));
        const end = self.win_start + self.win_len;
        var keep: u32 = 0; // Unconsumed bytes already in the window: moved, not read again.
        if (self.win_len > 0 and self.offset >= self.win_start and self.offset <= end) {
            keep = @intCast(end - self.offset);
        }
        assert(keep < n); // Called only when the window lacks a header or a frame that fits.
        if (keep > 0) {
            const at = self.offset - self.win_start;
            std.mem.copyForwards(u8, self.win[0..keep], self.win[at..][0..keep]);
        }
        self.win_len = 0; // A failed read leaves no stale claim.
        try read_exact(io, seg, self.win[keep..n], self.offset + keep);
        self.win_start = self.offset;
        self.win_len = n;
    }

    /// The length of the regular frame whose first bytes are `head` (a whole header), with
    /// `remaining` bytes left in the segment, or `null` when the header is irregular: all zero,
    /// `len` beyond `payload_bytes_max`, or a frame that does not fit in the segment.
    fn regular_total(head: []const u8, remaining: u64) ?u32 {
        assert(head.len == frame.frame_header_size);
        assert(remaining >= head.len);
        if (std.mem.allEqual(u8, head, 0)) return null;
        const len = std.mem.readInt(u32, head[0..4], .little);
        if (len > frame.payload_bytes_max) return null;
        const total = frame.frame_header_size + len;
        if (total > remaining) return null;
        return total;
    }

    /// The frame image at the cursor read straight from the file, for what the window does not
    /// serve: the whole header-or-window (`frame_window`) into `buf`. `null` when all bytes up
    /// to the segment end are zero (the clean end, ADR-0003 section 8).
    fn slow_image(self: *Reader, io: Io, seg: segment.Segment, remaining: u64) NextError!?[]u8 {
        assert(self.offset + remaining == self.length);
        assert(remaining >= 1);
        const head_size: u32 = @intCast(@min(remaining, frame.frame_header_size));
        try read_exact(io, seg, self.buf[0..head_size], self.offset);
        const head = self.buf[0..head_size];
        const want = self.frame_window(head, remaining);
        assert(want >= head_size);
        try read_exact(io, seg, self.buf[head_size..want], self.offset + head_size);
        if (std.mem.allEqual(u8, head, 0) and try self.zero_rest(io, seg)) return null;
        return self.buf[0..want];
    }

    /// How many bytes to read for the frame whose first bytes (up to a header) are `head`, with
    /// `remaining` bytes left in the segment: exactly the frame when the header is regular (a
    /// whole header that is not all zero, with a `len` that is legal and fits in the segment),
    /// otherwise the whole window `min(remaining, frame_bytes_max)`, so that the zero-tail and
    /// torn-tail checks see what they always saw.
    fn frame_window(self: *const Reader, head: []const u8, remaining: u64) u32 {
        assert(head.len <= frame.frame_header_size);
        assert(head.len == @min(remaining, frame.frame_header_size));
        assert(self.offset + remaining == self.length);
        const window: u32 = @intCast(@min(remaining, frame.frame_bytes_max));
        if (head.len < frame.frame_header_size) return window;
        const total = Reader.regular_total(head, remaining) orelse return window;
        assert(total <= window);
        return total;
    }

    /// True when every byte from the cursor to the end of the segment is zero.
    fn zero_rest(self: *const Reader, io: Io, seg: segment.Segment) NextError!bool {
        assert(self.offset < self.length);
        assert(self.length <= segment.segment_bytes_limit);
        return segment.zero_from(io, seg.file, self.offset, self.length) catch |err| switch (err) {
            error.TornWrite => return error.Corrupted, // The file ended under us.
            else => |other| return other,
        };
    }

    /// ADR-0003 section 8: a bad frame is a torn tail iff the segment is the newest, the bytes
    /// are not what a writer wrote at this position (`image` is the frame buffer) and no intact
    /// frame that proves them durable follows in the rest of the segment.
    fn tail_is_torn(
        self: *Reader,
        io: Io,
        seg: segment.Segment,
        image: []const u8,
    ) NextError!bool {
        assert(image.len <= frame.frame_bytes_max);
        assert(self.lsn < frame.lsn_limit);
        if (!self.is_newest()) return false;
        if (frame.intact(image, self.lsn)) return false; // Wrong by rule, not by a crash.
        if (try self.next_group_after(io, seg, image)) return false;
        return !(try self.proof_after(io, seg));
    }

    /// `TailRule.commit_frames`: true when the bad frame at the cursor was a commit point and an
    /// intact frame of any type starts right behind it. The writer made the commit point durable
    /// before it wrote that frame, so the damage is no crash. Clobbers the frame buffer.
    fn next_group_after(
        self: *Reader,
        io: Io,
        seg: segment.Segment,
        image: []const u8,
    ) NextError!bool {
        assert(image.len <= frame.frame_bytes_max);
        assert(self.offset < self.length);
        if (self.options.tail_rule != .commit_frames) return false; // `proof_after` decides.
        if (!frame.was_commit_point(image, self.lsn)) return false;
        const at = self.offset + frame.commit_point_size;
        const lsn_at = self.lsn + frame.commit_point_size;
        if (at + frame.frame_header_size > self.length or lsn_at >= frame.lsn_limit) return false;
        const head = self.buf[0..frame.frame_header_size];
        try read_exact(io, seg, head, at);
        const total = Reader.regular_total(head, self.length - at) orelse return false;
        try read_exact(io, seg, self.buf[0..total], at);
        return frame.intact(self.buf[0..total], lsn_at);
    }

    /// True when some offset after the cursor in the current segment starts a frame that is
    /// intact for its position and was written only once the frame at the cursor was durable
    /// (`TailRule.proves`). Clobbers the frame buffer.
    fn proof_after(self: *Reader, io: Io, seg: segment.Segment) NextError!bool {
        var window: [window_size]u8 = @splat(0);
        var base = self.offset + 1;
        for (0..windows_max) |_| {
            if (base + frame.frame_header_size > self.length) return false;
            const n: u32 = @intCast(@min(self.length - base, window_size));
            try read_exact(io, seg, window[0..n], base);
            if (try self.scan_window(io, seg, window[0..n], base)) return true;
            if (base + n == self.length) return false;
            base += window_stride;
        }
        // Proof: the segment is at most `segment_bytes_limit` long (`enter`), and `windows_max`
        // strides cover that many bytes (comptime-asserted), so `base` reaches the end first.
        unreachable;
    }

    /// Looks for such a frame starting inside `bytes`, which holds the segment bytes from
    /// file offset `base`: a cheap stored-LSN match first, the checksum only on a match.
    fn scan_window(
        self: *Reader,
        io: Io,
        seg: segment.Segment,
        bytes: []const u8,
        base: u64,
    ) NextError!bool {
        assert(bytes.len >= frame.frame_header_size);
        assert(base > self.offset);
        const candidates: u32 = @intCast(bytes.len - window_overlap);
        for (0..candidates) |y| {
            const at = base + y;
            const lsn_at = self.lsn + (at - self.offset);
            if (lsn_at >= frame.lsn_limit) return false; // Later offsets are further out.
            if (std.mem.readInt(u64, bytes[y + 8 ..][0..8], .little) != lsn_at) continue;
            const len = std.mem.readInt(u32, bytes[y..][0..4], .little);
            if (len > frame.payload_bytes_max) continue;
            const total = frame.frame_header_size + len;
            if (at + total > self.length) continue; // Cut short: not a whole frame.
            const frame_type: frame.Type = @fromBackingInt(bytes[y + frame.offset_type]);
            if (!self.options.tail_rule.proves(frame_type)) continue;
            try read_exact(io, seg, self.buf[0..total], at);
            if (self.is_proof(self.buf[0..total], lsn_at)) return true;
        }
        return false;
    }

    /// True when `image`, whose type may prove it, is an intact frame at `lsn_at` that was
    /// written only once the frame at the cursor was durable.
    fn is_proof(self: *const Reader, image: []const u8, lsn_at: Lsn) bool {
        assert(image.len >= frame.frame_header_size);
        assert(lsn_at > self.lsn);
        if (!frame.intact(image, lsn_at)) return false;
        if (self.options.tail_rule != .synced_frames) return true; // Its type is proof enough.
        const found = frame.decode(image, lsn_at) catch |err| switch (err) {
            // Written whole and wrong by rule: it does not say what was durable.
            error.TornWrite, error.ChecksumMismatch, error.Corrupted => return false,
        };
        return frame.synced_lsn(found.payload) >= self.lsn;
    }
};

test {
    // Contract tests live in their own files (800-line limit).
    _ = @import("reader_test.zig");
    _ = @import("reader_tail_test.zig");
    _ = @import("reader_window_test.zig");
}
