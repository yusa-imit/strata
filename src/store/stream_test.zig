//! Contract tests of `stream.zig`: a store that becomes another one, whatever it was before.

const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const changes_test = @import("changes_test.zig");
const fixtures = @import("store_fixtures.zig");
const Store = fixtures.Store;
const Transaction = fixtures.Transaction;

const gpa = testing.allocator;
const io = testing.io;

fn stream_of(store: *Store) ![]u8 {
    assert(!store.writing);
    assert(store.page_size == fixtures.small.page_size);
    var snapshot = try store.begin_read(io);
    defer snapshot.end(io);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try snapshot.write_to(io, &out.writer);
    return out.toOwnedSlice();
}

fn replace(store: *Store, bytes: []const u8) !void {
    assert(!store.writing);
    assert(store.page_size == fixtures.small.page_size);
    var source: std.Io.Reader = .fixed(bytes);
    var tx: Transaction = undefined;
    try fixtures.begin(store, io, &tx);
    errdefer tx.rollback(io);
    try tx.replace_all(io, &source);
    try tx.commit(io);
}

fn change(store: *Store, random: std.Random, ids: *std.ArrayList(u32), count: usize) !void {
    assert(!store.writing);
    assert(count < 1000);
    for (0..count) |_| {
        var tx: Transaction = undefined;
        try fixtures.begin(store, io, &tx);
        errdefer tx.rollback(io);
        try changes_test.change_some(&tx, random, ids);
        tx.note_set(@splat(random.int(u8)));
        try tx.commit(io);
    }
}

test "stream: a store becomes another one, larger or smaller, and goes on with it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var one: Store = undefined;
    try one.open(io, gpa, tmp.dir, "one.db", fixtures.small);
    defer one.close(io);
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    for (0..12) |round| {
        var other: Store = undefined;
        try other.open(io, gpa, tmp.dir, "other.db", fixtures.small);
        defer other.close(io);
        var own: std.ArrayList(u32) = .empty; // It has gone its own way since the last round.
        defer own.deinit(gpa);
        try change(&other, random, &own, random.uintLessThan(usize, 20));

        var reader = try other.begin_read(io);
        const seen = if (own.items.len > 0) try fixtures.peek(&reader, io, own.items[0]) else 0;
        try change(&one, random, &ids, round * 3);
        const bytes = try stream_of(&one);
        defer gpa.free(bytes);
        try replace(&other, bytes);
        try changes_test.expect_same(&one, &other);
        // Who was reading goes on with what there was.
        if (own.items.len > 0) {
            try testing.expectEqual(seen, try fixtures.peek(&reader, io, own.items[0]));
        }
        reader.end(io);

        for (0..20) |_| { // The same changes lead both on.
            var tx: Transaction = undefined;
            try fixtures.begin(&one, io, &tx);
            try changes_test.change_some(&tx, random, &ids);
            _ = try changes_test.commit_both(&tx, &other);
        }
        try changes_test.expect_same(&one, &other);
    }
}

test "stream: the free list comes along when no page goes to the log before the commit" {
    var one: Store = undefined;
    try one.open_memory(gpa, fixtures.small);
    defer one.close(io);
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    var lists_count: u32 = 0;
    for (0..20) |_| {
        try change(&one, random, &ids, 5);
        var reader = try one.begin_read(io);
        defer reader.end(io);
        lists_count += @intFromBool((try reader.counts(io)).free > 0);

        var other: Store = undefined;
        try other.open_memory(gpa, fixtures.small);
        defer other.close(io);
        const bytes = try stream_of(&one);
        defer gpa.free(bytes);
        try replace(&other, bytes);
        try changes_test.expect_same(&one, &other);
    }
    try testing.expect(lists_count > 10);
}

test "stream: one that is cut off or damaged leaves the store as it was" {
    var one: Store = undefined;
    try one.open_memory(gpa, fixtures.small);
    defer one.close(io);
    var other: Store = undefined;
    try other.open_memory(gpa, fixtures.small);
    defer other.close(io);
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    try change(&one, random, &ids, 30);
    var own: std.ArrayList(u32) = .empty;
    defer own.deinit(gpa);
    try change(&other, random, &own, 10);
    const before = try stream_of(&other);
    defer gpa.free(before);

    const bytes = try stream_of(&one);
    defer gpa.free(bytes);
    for (0..300) |round| {
        if (round % 2 == 0) {
            const len = random.uintLessThan(usize, bytes.len);
            try testing.expectError(error.Corrupted, replace(&other, bytes[0..len]));
        } else {
            // The numbers at the start and between the pages, which no checksum covers.
            const damaged = try gpa.dupe(u8, bytes);
            defer gpa.free(damaged);
            const at = random.uintLessThan(usize, 28);
            damaged[at] +%= 1 + random.uintLessThan(u8, 255);
            var source: std.Io.Reader = .fixed(damaged);
            var tx: Transaction = undefined;
            try fixtures.begin(&other, io, &tx);
            defer tx.rollback(io);
            try testing.expect(std.meta.isError(tx.replace_all(io, &source)));
        }
        const after = try stream_of(&other);
        defer gpa.free(after);
        try testing.expectEqualSlices(u8, before, after);
    }
}
