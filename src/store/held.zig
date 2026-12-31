//! The end of the log that is not in it yet: the frames of commits that somebody else has to agree
//! to first (ADR-0007 section 5). They have their LSNs already, those that they get in the log, so
//! the versions of pages in them are named as any others. Once a commit counts, its frames go to
//! the log in this order (`Disk.release_held`); if it is lost, they are forgotten, and the log has
//! never heard of them.
//!
//! Invariant: each frame begins where the one before it ends.
//! Allocation: a copy of each frame's payload, and the queue, from the `gpa` of each call.
//! Thread-safety: none; `Disk.lock` guards it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const frame = @import("../wal/frame.zig");

const Lsn = frame.Lsn;

pub const Frame = struct {
    lsn: Lsn,
    type: frame.Type,
    payload: []const u8,

    fn end(self: *const Frame) Lsn {
        assert(self.lsn >= frame.lsn_first);
        assert(self.payload.len <= frame.payload_bytes_max);
        return self.lsn + frame.frame_header_size + self.payload.len;
    }
};

pub const Held = struct {
    frames: std.Deque(Frame),

    pub const empty: Held = .{ .frames = .empty };

    pub fn deinit(self: *Held, gpa: Allocator) void {
        self.cut(gpa, 0);
        assert(self.frames.len == 0);
        self.frames.deinit(gpa);
        self.* = undefined;
    }

    /// Where the next frame begins, or null if there is none here.
    pub fn end(self: *const Held) ?Lsn {
        const last = self.frames.back() orelse return null;
        assert(last.lsn >= self.frames.front().?.lsn);
        assert(last.end() > last.lsn);
        return last.end();
    }

    /// The payload of the frame at `lsn` is what `parts` are together.
    pub fn push(
        self: *Held,
        gpa: Allocator,
        lsn: Lsn,
        frame_type: frame.Type,
        parts: []const []const u8,
    ) Allocator.Error!void {
        assert(lsn >= frame.lsn_first);
        if (self.end()) |last| assert(lsn == last);
        const payload = try std.mem.concat(gpa, u8, parts);
        errdefer gpa.free(payload);
        assert(payload.len <= frame.payload_bytes_max);
        try self.frames.pushBack(gpa, .{ .lsn = lsn, .type = frame_type, .payload = payload });
    }

    /// The first one, whose payload stays where it is until `pop`.
    pub fn first(self: *const Held) ?Frame {
        const found = self.frames.front() orelse return null;
        assert(found.lsn >= frame.lsn_first);
        assert(found.end() <= self.end().?);
        return found;
    }

    /// The log has the first one now.
    pub fn pop(self: *Held, gpa: Allocator) void {
        const gone = self.frames.popFront().?;
        assert(gone.lsn >= frame.lsn_first);
        if (self.frames.front()) |next| assert(next.lsn == gone.end());
        gpa.free(gone.payload);
    }

    /// Forgets all frames from `lsn` on.
    pub fn cut(self: *Held, gpa: Allocator, lsn: Lsn) void {
        assert(lsn < frame.lsn_limit);
        while (self.frames.back()) |last| {
            if (last.lsn < lsn) break;
            gpa.free(last.payload);
            assert(self.frames.popBack() != null);
        }
        if (self.frames.front()) |kept| assert(kept.lsn < lsn);
    }

    /// Copies the bytes that the log will have at `at`, all in one frame. False if the frame is not
    /// here: the log has it then.
    pub fn read(self: *const Held, at: Lsn, buf: []u8) bool {
        assert(buf.len >= 1);
        const from = self.frames.front() orelse return false;
        if (at < from.lsn) return false;
        const found = self.find(at);
        assert(found.lsn + frame.frame_header_size <= at);
        const start: usize = @intCast(at - found.lsn - frame.frame_header_size);
        @memcpy(buf, found.payload[start..][0..buf.len]);
        return true;
    }

    /// The frame with `at` in it.
    fn find(self: *const Held, at: Lsn) Frame {
        var low: usize = 0;
        var high: usize = self.frames.len;
        assert(high >= 1);
        for (0..64) |_| { // Halves a range of at most `2^64`.
            if (high - low == 1) break;
            const middle = low + @divFloor(high - low, 2);
            if (self.frames.at(middle).lsn <= at) low = middle else high = middle;
        }
        const found = self.frames.at(low);
        assert(found.lsn <= at);
        assert(at < found.end());
        return found;
    }
};

test "held: frames are read, given to the log from the front and cut from the back" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var held: Held = .empty;
    defer held.deinit(gpa);

    const head = frame.frame_header_size;
    try testing.expectEqual(null, held.end());
    try testing.expect(held.first() == null);
    try held.push(gpa, 100, .page_images, &.{ "one", "two" });
    try held.push(gpa, 100 + head + 6, .commit, &.{"three"});
    const third = 100 + 2 * head + 11;
    try testing.expectEqual(third, held.end().?);
    try held.push(gpa, third, .commit, &.{"four"});

    var buf: [3]u8 = undefined;
    try testing.expect(held.read(100 + head + 2, &buf));
    try testing.expectEqualStrings("etw", &buf);
    try testing.expect(held.read(third + head + 1, &buf));
    try testing.expectEqualStrings("our", &buf);
    try testing.expect(!held.read(99, &buf));

    try testing.expectEqualStrings("onetwo", held.first().?.payload);
    held.pop(gpa);
    try testing.expect(!held.read(100 + head, &buf));
    held.cut(gpa, third);
    try testing.expectEqual(third, held.end().?);
    try testing.expectEqualStrings("three", held.first().?.payload);
    held.cut(gpa, held.first().?.lsn);
    try testing.expectEqual(null, held.end());
}
