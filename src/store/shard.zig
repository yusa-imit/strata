//! One part of the pages of a store (ADR-0006 section 5): the versions and the cached frames of
//! every page whose id falls to it, under a lock of its own. Readers of different pages so rarely
//! meet, however many threads there are.
//!
//! Lock order: a shard's lock may be held while the store's or the disk's is taken, never the other
//! way round, and nobody holds two shards. No lock is held while a file is read or written.
//!
//! What a reader finds here depends on the commit it reads at, not on when it asks: a commit adds
//! versions that nobody looks for before `Store.committed` names it, and a version goes only when
//! no snapshot and no transaction can see it.
//! Allocation: as `versions.zig` and `frames.zig` say.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const frame = @import("../wal/frame.zig");
const Disk = @import("disk.zig").Disk;
const errors = @import("errors.zig");
const Frames = @import("frames.zig").Frames;
const Key = @import("frames.zig").Key;
const Versions = @import("versions.zig").Versions;
const View = @import("store.zig").View;

const Lsn = frame.Lsn;
const Error = errors.Error;

pub const Shard = struct {
    /// Each shard has cache lines of its own: threads at two of them do not slow each other.
    mutex: Io.Mutex align(std.atomic.cache_line),
    /// A page has been read into the cache, or could not be.
    loaded: Io.Condition,
    versions: Versions,
    frames: Frames,
    /// Since `init`.
    reads: Reads = .{},

    /// How many pages the readers have found in the cache, and how many had to come from a file.
    pub const Reads = struct { hits: u64 = 0, misses: u64 = 0 };

    pub fn init(page_size: u32, frames_max: u32) Shard {
        assert(frames_max >= 1);
        assert(page_size >= 512);
        return .{
            .mutex = .init,
            .loaded = .init,
            .versions = .empty,
            .frames = .init(page_size, frames_max),
        };
    }

    pub fn deinit(self: *Shard, gpa: Allocator) void {
        assert(self.mutex.tryLock()); // Nobody is here any more.
        assert(self.versions.newest.count() <= self.versions.count);
        self.versions.deinit(gpa);
        self.frames.deinit(gpa);
        self.* = undefined;
    }

    pub fn lock(self: *Shard, io: Io) void {
        comptime assert(spins_max >= 1);
        // Whoever has the lock is done in less time than it takes to go to sleep.
        for (0..spins_max) |_| {
            if (self.mutex.tryLock()) return;
            std.atomic.spinLoopHint();
        }
        self.mutex.lockUncancelable(io);
    }

    pub fn unlock(self: *Shard, io: Io) void {
        assert(self.frames.held <= self.frames.slots.items.len);
        self.mutex.unlock(io);
    }

    /// Page `id` as a reader at commit `upto` sees it, pinned in the cache.
    pub fn read(
        self: *Shard,
        io: Io,
        gpa: Allocator,
        disk: ?*Disk,
        id: u32,
        upto: Lsn,
    ) Error!View {
        assert(id >= 1);
        assert(upto < frame.lsn_limit);
        self.lock(io);
        defer self.unlock(io);

        while (true) {
            const version = self.versions.find(id, upto);
            const key: Key = .{ .id = id, .lsn = if (version) |found| found.lsn else 0 };
            const slot = self.frames.find(key) orelse {
                const from = disk orelse return error.Corrupted; // Never written.
                self.reads.misses += 1;
                return self.load(io, gpa, from, key, if (version) |found| found.at else null);
            };
            if (self.frames.is_ready(slot)) {
                self.reads.hits += 1;
                self.frames.pin(slot);
                return .{ .id = id, .bytes = self.frames.bytes_of(slot), .slot = slot };
            }
            // Somebody else is reading it. The version may have moved to the page file afterwards,
            // or the read may have failed: look again.
            self.loaded.waitUncancelable(io, &self.mutex);
        }
    }

    /// Reads a page that the cache does not have. The lock is held, but not while the disk works.
    fn load(self: *Shard, io: Io, gpa: Allocator, disk: *Disk, key: Key, at: ?Lsn) Error!View {
        assert(key.id >= 1);
        const slot = try self.frames.claim(gpa, key);
        const bytes = self.frames.bytes_of(slot);
        const place = disk.locate(io, key.id, at) catch |err| {
            self.frames.abandon(gpa, slot);
            return err;
        };
        assert(bytes.len == self.frames.page_size);
        self.unlock(io);
        const result = disk.read(io, key.id, place, bytes);
        self.lock(io);
        defer self.loaded.broadcast(io);

        result catch |err| {
            self.frames.abandon(gpa, slot);
            return err;
        };
        self.frames.ready(slot);
        assert(self.frames.is_ready(slot));
        return .{ .id = key.id, .bytes = bytes, .slot = slot };
    }

    pub fn release(self: *Shard, io: Io, gpa: Allocator, view: View) void {
        assert(view.id >= 1);
        self.lock(io);
        defer self.unlock(io);

        assert(self.frames.is_ready(view.slot));
        assert(self.frames.bytes_of(view.slot).ptr == view.bytes.ptr);
        self.frames.unpin(gpa, view.slot);
    }
};

/// Attempts to get the lock before a thread sleeps.
const spins_max: u32 = 100;
