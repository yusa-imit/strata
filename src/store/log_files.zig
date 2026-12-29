//! Reading page images back from the log (ADR-0006 section 5). An image is found by its LSN, the
//! position of its first byte in the stream of frames, so nothing has to know in which segment it
//! is but this file, which has handles of its own.
//!
//! The log of one long transaction can have thousands of segments, and a process may often have no
//! more than 256 open files. So at most `slots_max` handles stay open for the next read, those of
//! the segments that were read last. If all of them are in use, a read opens one for itself.
//!
//! Invariants: `live` is strictly ascending by `first_lsn`, which names a segment even when a new
//! log counts its segments from 1 again; the live segments follow each other without a gap, so the
//! one that holds an LSN is the last one that starts at or before it. A segment that was let go
//! stays open, `gone`, until its last reader is done.
//! Allocation: `live`, from the `gpa` of each call.
//! Thread-safety: none; the disk's lock guards all of it. A read happens without it, between
//! `acquire` and `release`. The bytes read were written before their commit became visible, and no
//! byte of the log is ever written twice.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const file = @import("../file/file.zig");
const frame = @import("../wal/frame.zig");
const segment = @import("../wal/segment.zig");

const Lsn = frame.Lsn;

pub const slots_max = 64;

const Segment = struct {
    index: u32,
    first_lsn: Lsn,

    fn is_after(at: Lsn, item: Segment) std.math.Order {
        return if (item.first_lsn <= at) .gt else .lt;
    }
};

/// A segment with an open handle.
const Slot = struct {
    first_lsn: Lsn,
    handle: file.File,
    readers: u32,
    gone: bool,
    /// The `clock` of its last read.
    used_at: u64,
};

/// A segment held open for one read.
pub const Hold = struct {
    first_lsn: Lsn,
    handle: file.File,
    offset: u64,
    /// The handle is for this read alone.
    is_own: bool,

    /// Reads exactly `buf.len` bytes of the image.
    pub fn read(self: Hold, io: Io, buf: []u8) file.ReadError!void {
        assert(self.offset >= segment.segment_header_size);
        assert(buf.len <= frame.payload_bytes_max);
        try self.handle.readAtAll(io, buf, self.offset);
    }
};

pub const LogFiles = struct {
    /// Where the live segments are; borrowed. Null if there has never been one.
    dir: ?Io.Dir,
    live: std.ArrayList(Segment),
    slots: [slots_max]?Slot,
    clock: u64,

    pub const empty: LogFiles = .{
        .dir = null,
        .live = .empty,
        .slots = @splat(null),
        .clock = 0,
    };

    /// Closes every handle; nobody may be reading.
    pub fn deinit(self: *LogFiles, io: Io, gpa: Allocator) void {
        assert(self.live.items.len <= std.math.maxInt(u32));
        for (&self.slots) |*place| {
            const slot = place.* orelse continue;
            assert(slot.readers == 0);
            slot.handle.close(io);
        }
        self.live.deinit(gpa);
        self.* = undefined;
    }

    /// The index of the newest live segment here, or 0.
    pub fn newest(self: *const LogFiles) u32 {
        const items = self.live.items;
        if (items.len == 0) return 0;
        const last = items[items.len - 1];
        assert(last.index >= 1);
        assert(last.first_lsn >= frame.lsn_first);
        return last.index;
    }

    /// Notes segment `index` in `dir`, newer than all that are here. `dir` has to stay open until
    /// `forget` lets go of all segments.
    pub fn add(
        self: *LogFiles,
        gpa: Allocator,
        dir: Io.Dir,
        index: u32,
        first_lsn: Lsn,
    ) Allocator.Error!void {
        assert(index > self.newest());
        const items = self.live.items;
        if (items.len > 0) assert(first_lsn > items[items.len - 1].first_lsn);
        try self.live.append(gpa, .{ .index = index, .first_lsn = first_lsn });
        self.dir = dir;
    }

    /// The segment with the image at `at`, kept open until `release`.
    pub fn acquire(self: *LogFiles, io: Io, at: Lsn) file.OpenError!Hold {
        assert(at >= frame.lsn_first);
        const items = self.live.items;
        const next = std.sort.lowerBound(Segment, items, at, Segment.is_after);
        assert(next >= 1); // Proof: only images in live segments are in `Versions`.
        const first_lsn = items[next - 1].first_lsn;
        assert(first_lsn <= at);
        const offset = segment.segment_header_size + (at - first_lsn);
        self.clock += 1;

        if (self.find(first_lsn)) |slot| {
            assert(!slot.gone); // Whoever lets a segment go has forgotten its images first.
            slot.readers += 1;
            slot.used_at = self.clock;
            const handle = slot.handle;
            return .{ .first_lsn = first_lsn, .handle = handle, .offset = offset, .is_own = false };
        }
        const place = self.make_room(io);
        const handle = try open(io, self.dir.?, items[next - 1].index);
        if (place) |free| free.* = .{
            .first_lsn = first_lsn,
            .handle = handle,
            .readers = 1,
            .gone = false,
            .used_at = self.clock,
        };
        const is_own = place == null;
        return .{ .first_lsn = first_lsn, .handle = handle, .offset = offset, .is_own = is_own };
    }

    fn open(io: Io, dir: Io.Dir, index: u32) file.OpenError!file.File {
        assert(index >= 1);
        var name: [segment.name_size]u8 = @splat(0);
        segment.format_name(index, &name);
        const handle = try file.File.open(io, dir, &name, .{ .mode = .read_only });
        assert(!handle.direct);
        return handle;
    }

    fn find(self: *LogFiles, first_lsn: Lsn) ?*Slot {
        assert(first_lsn >= frame.lsn_first);
        assert(self.slots.len == slots_max);
        for (&self.slots) |*place| {
            if (place.*) |*slot| if (slot.first_lsn == first_lsn) return slot;
        }
        return null;
    }

    /// An empty slot, if need be the one of the handle that nobody has used for the longest time.
    /// Null if all are in use.
    fn make_room(self: *LogFiles, io: Io) ?*?Slot {
        var oldest: ?*?Slot = null;
        for (&self.slots) |*place| {
            const slot = place.* orelse return place;
            assert(slot.used_at < self.clock);
            if (slot.readers > 0) continue;
            assert(!slot.gone); // It would be closed.
            if (oldest) |other| if (other.*.?.used_at < slot.used_at) continue;
            oldest = place;
        }
        const place = oldest orelse return null;
        place.*.?.handle.close(io);
        place.* = null;
        return place;
    }

    pub fn release(self: *LogFiles, io: Io, hold: Hold) void {
        assert(hold.first_lsn >= frame.lsn_first);
        if (hold.is_own) return hold.handle.close(io);
        for (&self.slots) |*place| {
            const slot = if (place.*) |*slot| slot else continue;
            if (slot.first_lsn != hold.first_lsn) continue;
            assert(slot.readers >= 1);
            slot.readers -= 1;
            if (!slot.gone or slot.readers > 0) return;
            slot.handle.close(io);
            place.* = null;
            return;
        }
        unreachable; // Proof: a slot with a reader stays.
    }

    /// Lets go of the segments that end before `needed_from`, or of all when it is null: nobody
    /// will ask for an image in them again.
    pub fn forget(self: *LogFiles, io: Io, needed_from: ?Lsn) void {
        const items = self.live.items;
        assert(items.len <= std.math.maxInt(u32));
        // The one that holds the LSN stays, and so does the newest one, which is still growing.
        const gone_count = if (needed_from) |lsn|
            std.sort.lowerBound(Segment, items, lsn, Segment.is_after) -| 1
        else
            items.len;
        const kept_from =
            if (gone_count < items.len) items[gone_count].first_lsn else frame.lsn_limit;
        self.live.replaceRangeAssumeCapacity(0, gone_count, &.{});
        assert(self.live.items.len + gone_count == items.len);

        for (&self.slots) |*place| {
            const slot = if (place.*) |*slot| slot else continue;
            if (slot.first_lsn >= kept_from) continue;
            slot.gone = true;
            if (slot.readers > 0) continue;
            slot.handle.close(io);
            place.* = null;
        }
    }
};
