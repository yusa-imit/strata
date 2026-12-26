//! Records of any length, although a frame holds less than 1 MiB (ADR-0003 section 6).
//!
//! `append` writes a record that fits as one plain frame, and a longer one as `part` frames, one
//! behind the other. Each says the type and the length of the whole record and where its bytes
//! belong in it. `Joiner` takes the frames that a replay delivers and returns whole records.
//!
//! A record counts once all of its parts are in the log. If an append fails or the process ends
//! in the middle of one, the parts before that stay behind. Nobody was told that the record is
//! in the log, so `Joiner` drops them as soon as another record starts, and at the end of the
//! log. Other parts than the last cannot be missing: a reader finds damage and gaps in the
//! frames themselves. A part that does not continue the one before is therefore `Corrupted`.
//!
//! A commit covers the record if it covers `Span.last_lsn`. A checkpoint that makes the record
//! the start of the log names `Span.first_lsn`.
//!
//! Allocation: `append` none. `Joiner` keeps one buffer, as long as the longest record that was
//! in parts, up to a limit that its caller sets.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const frame = @import("frame.zig");
const writer = @import("writer.zig");

pub const Lsn = frame.Lsn;
const Writer = writer.Writer;

/// The first and the last frame of a record; the same one if it fits a frame.
pub const Span = struct { first_lsn: Lsn, last_lsn: Lsn };

/// A frame is gathered from at most so many slices, its prefix included.
const slices_max: u32 = 16;

/// Writes the concatenation of `slices` as one record. A record of more than `part_bytes_max`
/// bytes, at most `frame.part_bytes_max`, goes out in parts. `InvalidFrame` if `frame_type` is
/// not one of a consumer (`frame.is_record`); the other errors are those of `Writer.append`.
/// After an error the record is not in the log, and it may be appended again.
pub fn append(
    log: *Writer,
    io: Io,
    frame_type: frame.Type,
    slices: []const []const u8,
    part_bytes_max: u32,
) writer.AppendError!Span {
    assert(part_bytes_max >= 1);
    assert(part_bytes_max <= frame.part_bytes_max);
    if (!frame.is_record(frame_type)) return error.InvalidFrame;
    var total: u64 = 0;
    for (slices) |slice| total += slice.len;
    if (total <= part_bytes_max) {
        const lsn = try log.append_parts(io, frame_type, slices);
        return .{ .first_lsn = lsn, .last_lsn = lsn };
    }
    if (total >= frame.lsn_limit) return error.PayloadTooLarge;

    var source: Source = .{ .slices = slices, .index = 0, .used = 0 };
    var span: Span = .{ .first_lsn = 0, .last_lsn = 0 };
    var offset: u64 = 0;
    while (offset < total) { // Bounded: every part takes at least one byte.
        const prefix = frame.part_prefix(frame_type, total, offset);
        var gathered: [slices_max][]const u8 = undefined;
        gathered[0] = &prefix;
        const taken = source.take(gathered[1..], part_bytes_max);
        span.last_lsn = try log.append_parts(io, .part, gathered[0 .. 1 + taken.count]);
        if (offset == 0) span.first_lsn = span.last_lsn;
        offset += taken.len;
    }
    assert(offset == total);
    assert(span.first_lsn < span.last_lsn);
    return span;
}

/// Where `append` is in the slices of its caller.
const Source = struct {
    slices: []const []const u8,
    index: usize,
    /// Bytes of `slices[index]` that are written.
    used: usize,

    const Taken = struct { count: usize, len: u32 };

    /// Fills `out` with the next bytes, at most `len_max` and at least one. The caller knows that
    /// there are some.
    fn take(self: *Source, out: [][]const u8, len_max: u32) Taken {
        assert(out.len >= 1);
        assert(len_max >= 1);
        var taken: Taken = .{ .count = 0, .len = 0 };
        while (self.index < self.slices.len) {
            const rest = self.slices[self.index][self.used..];
            const len: u32 = @intCast(@min(rest.len, len_max - taken.len));
            if (len > 0) {
                out[taken.count] = rest[0..len];
                taken.count += 1;
                taken.len += len;
                self.used += len;
            }
            if (len == rest.len) {
                self.index += 1;
                self.used = 0;
            }
            if (taken.len == len_max or taken.count == out.len) break;
        }
        assert(taken.len >= 1);
        return taken;
    }
};

/// A whole record. `payload` is valid until the next call of `take`, or as long as the frame it
/// came from.
pub const Record = struct { first_lsn: Lsn, frame_type: frame.Type, payload: []const u8 };

pub const JoinError = error{ Corrupted, RecordTooLong, OutOfMemory };

pub const Joiner = struct {
    gpa: Allocator,
    /// A record in parts that is longer than this is `RecordTooLong`.
    record_bytes_max: usize,
    buf: []u8,
    /// The record that `buf` has the first `joined` bytes of; meaningless while that is 0.
    frame_type: frame.Type,
    first_lsn: Lsn,
    total: usize,
    joined: usize,

    /// Allocates nothing yet.
    pub fn init(gpa: Allocator, record_bytes_max: usize) Joiner {
        assert(record_bytes_max >= 1);
        assert(record_bytes_max < frame.lsn_limit);
        return .{
            .gpa = gpa,
            .record_bytes_max = record_bytes_max,
            .buf = &.{},
            .frame_type = .record,
            .first_lsn = 0,
            .total = 0,
            .joined = 0,
        };
    }

    pub fn deinit(self: *Joiner) void {
        assert(self.joined <= self.total);
        assert(self.total <= self.buf.len);
        self.gpa.free(self.buf);
        self.* = undefined;
    }

    /// Takes the next frame of the log and returns the record that is whole with it, or null: for
    /// a part before the last, and for the frames that are no records. To be called with every
    /// frame of a replay, in order.
    pub fn take(self: *Joiner, f: frame.Frame) JoinError!?Record {
        assert(f.lsn >= frame.lsn_first);
        assert(self.joined <= self.total);
        if (f.frame_type == .synced) return null; // The writer puts it wherever a sync ended.
        if (f.frame_type == .part) return self.join(f.lsn, frame.part_of(f.payload));
        self.joined = 0; // Whatever was there has no end.
        if (!frame.is_record(f.frame_type)) return null;
        return .{ .first_lsn = f.lsn, .frame_type = f.frame_type, .payload = f.payload };
    }

    fn join(self: *Joiner, lsn: Lsn, part: frame.Part) JoinError!?Record {
        assert(part.data.len >= 1);
        assert(part.offset < part.total);
        if (part.offset == 0) {
            if (part.total > self.record_bytes_max) return error.RecordTooLong;
            self.joined = 0;
            self.total = 0;
            const total: usize = @intCast(part.total);
            if (self.buf.len < total) {
                self.gpa.free(self.buf); // Freed first: a record may take a good part of memory.
                self.buf = &.{};
                self.buf = try self.gpa.alloc(u8, total);
            }
            self.total = total;
            self.frame_type = part.record_type;
            self.first_lsn = lsn;
        } else {
            const is_next = self.joined > 0 and self.joined == part.offset;
            if (!is_next or self.total != part.total) return error.Corrupted;
            if (self.frame_type != part.record_type) return error.Corrupted;
        }
        @memcpy(self.buf[self.joined..][0..part.data.len], part.data);
        self.joined += part.data.len;
        if (self.joined < self.total) return null;
        self.joined = 0;
        return .{
            .first_lsn = self.first_lsn,
            .frame_type = self.frame_type,
            .payload = self.buf[0..self.total],
        };
    }
};

test {
    _ = @import("long_record_test.zig"); // Contract tests live in their own file.
}
