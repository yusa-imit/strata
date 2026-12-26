//! Reading page images back from the log (ADR-0006 section 5). An image is found by its LSN, the
//! position of its first byte in the stream of frames, so nothing has to know in which segment it
//! is but this file, which keeps a handle of its own to each live segment.
//!
//! Invariants: `list` is strictly ascending by `first_lsn`, which names a segment even when a new
//! log counts its segments from 1 again; the live segments follow each other without a gap, so the
//! one that holds an LSN is the last one that starts at or before it. A segment that was let go
//! stays open, `gone`, until its last reader is done.
//! Allocation: `list`, from the `gpa` of each call.
//! Thread-safety: none; the disk's lock guards the list. A read happens without it, between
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

const Entry = struct {
    index: u32,
    first_lsn: Lsn,
    handle: file.File,
    readers: u32,
    gone: bool,
};

/// A segment held open for one read.
pub const Hold = struct {
    first_lsn: Lsn,
    handle: file.File,
    offset: u64,

    /// Reads exactly `buf.len` bytes of the image.
    pub fn read(self: Hold, io: Io, buf: []u8) file.ReadError!void {
        assert(self.offset >= segment.segment_header_size);
        assert(buf.len <= frame.payload_bytes_max);
        try self.handle.readAtAll(io, buf, self.offset);
    }
};

pub const LogFiles = struct {
    list: std.ArrayList(Entry),

    pub const empty: LogFiles = .{ .list = .empty };

    /// Closes every handle; nobody may be reading.
    pub fn deinit(self: *LogFiles, io: Io, gpa: Allocator) void {
        assert(self.list.items.len <= std.math.maxInt(u32));
        for (self.list.items) |entry| {
            assert(entry.readers == 0);
            entry.handle.close(io);
        }
        self.list.deinit(gpa);
        self.* = undefined;
    }

    /// The index of the newest live segment here, or 0.
    pub fn newest(self: *const LogFiles) u32 {
        const items = self.list.items;
        if (items.len == 0) return 0;
        const last = items[items.len - 1];
        assert(last.index >= 1);
        assert(!last.gone or last.readers >= 1);
        return if (last.gone) 0 else last.index;
    }

    /// Opens segment `index`, which must not be here.
    pub fn open(io: Io, dir: Io.Dir, index: u32) file.OpenError!file.File {
        assert(index >= 1);
        var name: [segment.name_size]u8 = @splat(0);
        segment.format_name(index, &name);
        const handle = try file.File.open(io, dir, &name, .{ .mode = .read_only });
        assert(!handle.direct);
        return handle;
    }

    /// Takes over `handle`, opened on segment `index`, newer than all that are here.
    pub fn add(
        self: *LogFiles,
        gpa: Allocator,
        index: u32,
        first_lsn: Lsn,
        handle: file.File,
    ) Allocator.Error!void {
        assert(index > self.newest());
        const items = self.list.items;
        if (items.len > 0) assert(first_lsn > items[items.len - 1].first_lsn);
        try self.list.append(gpa, .{
            .index = index,
            .first_lsn = first_lsn,
            .handle = handle,
            .readers = 0,
            .gone = false,
        });
    }

    /// The segment with the image at `at`, kept open until `release`.
    pub fn acquire(self: *LogFiles, at: Lsn) Hold {
        assert(at >= frame.lsn_first);
        var position = self.list.items.len;
        for (0..self.list.items.len) |_| {
            position -= 1;
            const entry = &self.list.items[position];
            if (entry.first_lsn > at) continue;
            assert(!entry.gone); // Whoever lets a segment go has forgotten its images first.
            entry.readers += 1;
            const offset = segment.segment_header_size + (at - entry.first_lsn);
            return .{ .first_lsn = entry.first_lsn, .handle = entry.handle, .offset = offset };
        }
        unreachable; // Proof: only images in live segments are in `Versions`.
    }

    pub fn release(self: *LogFiles, io: Io, hold: Hold) void {
        assert(hold.first_lsn >= frame.lsn_first);
        for (self.list.items, 0..) |*entry, position| {
            if (entry.first_lsn != hold.first_lsn) continue;
            assert(entry.readers >= 1);
            entry.readers -= 1;
            if (entry.gone and entry.readers == 0) {
                entry.handle.close(io);
                _ = self.list.orderedRemove(position);
            }
            return;
        }
        unreachable; // Proof: a segment with a reader stays in the list.
    }

    /// Lets go of the segments that end before `needed_from`, or of all when it is null: nobody
    /// will ask for an image in them again.
    pub fn forget(self: *LogFiles, io: Io, needed_from: ?Lsn) void {
        const count = self.list.items.len;
        assert(count <= std.math.maxInt(u32));
        var kept: usize = 0;
        for (0..count) |position| {
            var entry = self.list.items[position];
            const next_lsn = if (position + 1 < count)
                self.list.items[position + 1].first_lsn
            else
                frame.lsn_limit; // The newest one is still growing.
            assert(next_lsn > entry.first_lsn);
            if (needed_from) |lsn| {
                if (next_lsn <= lsn) entry.gone = true;
            } else entry.gone = true;
            if (entry.gone and entry.readers == 0) {
                entry.handle.close(io);
                continue;
            }
            self.list.items[kept] = entry;
            kept += 1;
        }
        self.list.shrinkRetainingCapacity(kept);
    }
};
