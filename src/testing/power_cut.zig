//! strata.testing.power_cut — what a disk may hold after a power cut in which only part of the
//! unsynced changes got through.
//!
//! A `Disk` is told by `FaultIo` (`Plan.disk`) about every change made to the files of the
//! directories it adopted: writes, resizes, creates, deletes and syncs. The real files are
//! written as usual; the `Disk` keeps, in memory, what the last syncs made durable plus the list
//! of changes since. `survive` then writes one possible outcome of a cut into a fresh directory,
//! and may be called many times for the same cut, each time with another outcome.
//!
//! Model: a sync of a file makes its bytes and its length durable, a sync of a directory makes
//! its names durable, and nothing else orders anything. So after a cut, each 512 byte sector of
//! a file holds any one of the versions it had since that file's last sync, the length is any
//! one of the lengths it had since then, and each name created or deleted since the directory's
//! last sync is there or not, all chosen independently. One sector is never torn (ADR-0002
//! section 6). A sector past the durable end that never got through reads as zeros, or, with
//! `Loss.random.stale`, as arbitrary bytes, which is what a filesystem that publishes a length
//! before the data can show. This is harsher than a journaling filesystem and is still a model:
//! no real power was cut, and firmware that lies about a flush is not covered.
//!
//! The cut itself: with `cut_after` set, the change with that number (0-based, syncs included)
//! and every later one fail with an I/O error and have no effect, on the files or in the model.
//! So a caller can stop a run at every single change in turn.
//!
//! A sync that fails (`sync_failed`) has lost every change of that file since its last one: later
//! reads still show them, but no later sync makes them durable, which is how Linux does it.
//!
//! Directories that are created or deleted in an adopted one are names like those of files; one
//! whose name is gone after the cut takes everything in it along. A file is renamed as a whole:
//! after the cut it has the new name, and whatever had that before is gone, or all is as if there
//! had been no rename.
//!
//! Not modeled: renames of directories, two handles writing one file under two names, and
//! `fdatasync` through `file.platform`, which does not go through `Io` (use the `.fsync` policy).
//! Files are known by inode, so a file may be closed and opened again freely.
//!
//! Allocation: a test double, so it allocates as it goes, from the `gpa` given to `init`. An
//! allocation failure latches `out_of_memory`, which `survive` reports. Not thread-safe.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The unit a disk writes whole or not at all (ADR-0002 section 6).
pub const sector_size: u32 = 512;
/// Longest file name and directory path the model keeps.
pub const name_len_max: u32 = 64;
/// Entries `adopt` reads from one directory at most.
const adopt_entries_max: u32 = 1 << 16;
const file_bytes_max: usize = 1 << 30;

/// What happens to the changes that no sync made durable.
pub const Loss = union(enum) {
    /// All of them are lost.
    everything,
    /// All of them got through.
    nothing,
    /// Each sector, length and name decides for itself; see the file header.
    random: Chance,
};

pub const Chance = struct {
    source: std.Random,
    /// Sectors past the durable end that never got through hold arbitrary bytes, not zeros.
    stale: bool,
    /// Directory (as adopted) in which the changes are at risk: the changes to every other one
    /// all got through. Null puts them all at risk.
    only: ?[]const u8,
};

pub const SurviveError = error{ OutOfMemory, InputOutput };
pub const AdoptError = error{ OutOfMemory, InputOutput };

const Change = union(enum) {
    write: struct { offset: u64, bytes: []u8 },
    resize: u64,
};

/// One file: its bytes at the last sync and the changes since, oldest first.
const Node = struct {
    inode: Io.File.INode,
    durable: std.ArrayList(u8),
    changes: std.ArrayList(Change),
};

const Text = struct {
    bytes: [name_len_max]u8,
    len: u8,

    fn from(text: []const u8) Text {
        assert(text.len >= 1);
        assert(text.len <= name_len_max);
        var result: Text = .{ .bytes = @splat(0), .len = @intCast(text.len) };
        @memcpy(result.bytes[0..text.len], text);
        return result;
    }

    fn slice(self: *const Text) []const u8 {
        assert(self.len >= 1);
        assert(self.len <= name_len_max);
        return self.bytes[0..self.len];
    }
};

const Directory = struct {
    inode: Io.File.INode,
    path: Text,
    /// Null for an adopted one, which always survives.
    parent: ?u32 = null,
    /// It has not been deleted, so its inode is still its own.
    live: bool = true,
};

/// One name in one directory. `touched` means it changed since the directory's last sync.
const Name = struct {
    directory: u32,
    /// Index of the file in `nodes`, or, if `is_directory`, in `directories`.
    node: u32,
    is_directory: bool = false,
    text: Text,
    on_disk: bool,
    live: bool,
    touched: bool,
    /// Never used again, unlike an index in `names`.
    id: u32,
    /// The name that a rename gave to this file, or to the one that took its place: if that one is
    /// there after a cut, this one is not.
    gone_with: ?u32 = null,

    fn less(_: void, a: Name, b: Name) bool {
        assert(a.directory == b.directory);
        assert(a.text.len >= 1);
        return std.mem.lessThan(u8, a.text.slice(), b.text.slice());
    }
};

pub const Disk = struct {
    gpa: Allocator,
    nodes: std.ArrayList(Node),
    names: std.ArrayList(Name),
    names_count: u32,
    directories: std.ArrayList(Directory),
    /// Changes seen so far, syncs included.
    calls: u32,
    /// The first change that never happens, or null.
    cut_after: ?u32,
    out_of_memory: bool,

    pub fn init(target: *Disk, gpa: Allocator) void {
        assert(sector_size >= 512);
        target.* = .{
            .gpa = gpa,
            .nodes = .empty,
            .names = .empty,
            .names_count = 0,
            .directories = .empty,
            .calls = 0,
            .cut_after = null,
            .out_of_memory = false,
        };
        assert(target.nodes.items.len == 0);
        assert(!target.is_off());
    }

    pub fn deinit(self: *Disk) void {
        assert(self.names.items.len <= std.math.maxInt(u32));
        assert(self.nodes.items.len <= std.math.maxInt(u32));
        for (self.nodes.items) |*node| {
            clear_changes(self.gpa, node);
            node.changes.deinit(self.gpa);
            node.durable.deinit(self.gpa);
        }
        self.nodes.deinit(self.gpa);
        self.names.deinit(self.gpa);
        self.directories.deinit(self.gpa);
        self.* = undefined;
    }

    /// True once a change was refused because the power is off.
    pub fn is_off(self: *const Disk) bool {
        assert(self.names.items.len <= std.math.maxInt(u32));
        const after = self.cut_after orelse return false;
        assert(self.calls <= after + 1);
        return self.calls > after;
    }

    /// Takes every file of `dir` (opened with iteration, on the inner `Io`) as durable, bytes
    /// and names. `path` is where `survive` puts them, relative to its output directory.
    pub fn adopt(self: *Disk, io: Io, dir: Io.Dir, path: []const u8) AdoptError!void {
        assert(path.len >= 1);
        assert(path.len <= name_len_max);
        const stat = dir.stat(io) catch return error.InputOutput;
        const directory: u32 = @intCast(self.directories.items.len);
        const names_before = self.names.items.len;
        try self.directories.append(self.gpa, .{ .inode = stat.inode, .path = .from(path) });
        var it = dir.iterate();
        for (0..adopt_entries_max) |_| {
            const entry = (it.next(io) catch return error.InputOutput) orelse break;
            if (entry.kind != .file) continue;
            try self.adopt_file(io, dir, directory, entry.name);
        } else return error.InputOutput; // Not a directory this model is meant for.
        // A directory lists its names in any order; an outcome must depend on its seed alone.
        std.mem.sort(Name, self.names.items[names_before..], {}, Name.less);
    }

    fn adopt_file(
        self: *Disk,
        io: Io,
        dir: Io.Dir,
        directory: u32,
        name: []const u8,
    ) AdoptError!void {
        assert(name.len >= 1);
        assert(directory < self.directories.items.len);
        const stat = dir.statFile(io, name, .{}) catch return error.InputOutput;
        const limit: Io.Limit = .limited(file_bytes_max);
        const bytes = dir.readFileAlloc(io, name, self.gpa, limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InputOutput,
        };
        const node: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.gpa, .{
            .inode = stat.inode,
            .durable = .fromOwnedSlice(bytes),
            .changes = .empty,
        });
        try self.names.append(self.gpa, .{
            .directory = directory,
            .node = node,
            .text = .from(name),
            .on_disk = true,
            .live = true,
            .touched = false,
            .id = self.next_id(),
        });
    }

    /// `adopt` of `dir` and of all directories in it, however deep.
    pub fn adopt_tree(self: *Disk, io: Io, dir: Io.Dir, path: []const u8) AdoptError!void {
        const first: u32 = @intCast(self.directories.items.len);
        try self.adopt(io, dir, path);
        for (first..first + adopt_entries_max) |parent| {
            if (parent == self.directories.items.len) break;
            try self.adopt_children(io, dir, path.len, @intCast(parent));
        } else return error.InputOutput; // Not a directory this model is meant for.
        assert(self.directories.items.len > first);
    }

    /// Adopts the directories in the one with the index `parent`, whose path begins with that of
    /// `top`, which is `top_len` long.
    fn adopt_children(
        self: *Disk,
        io: Io,
        top: Io.Dir,
        top_len: usize,
        parent: u32,
    ) AdoptError!void {
        const path = self.directories.items[parent].path;
        assert(path.len >= top_len);
        const relative = if (path.len == top_len) "." else path.slice()[top_len + 1 ..];
        var dir = top.openDir(io, relative, .{ .iterate = true }) catch return error.InputOutput;
        defer dir.close(io);

        var it = dir.iterate();
        for (0..adopt_entries_max) |_| {
            const entry = (it.next(io) catch return error.InputOutput) orelse break;
            if (entry.kind != .directory) continue;
            var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch {
                return error.InputOutput;
            };
            defer sub.close(io);

            const child: u32 = @intCast(self.directories.items.len);
            const sub_path = join(path.slice(), entry.name);
            try self.adopt(io, sub, sub_path.slice());
            assert(self.directories.items.len == child + 1);
            self.directories.items[child].parent = parent;
            try self.names.append(self.gpa, .{
                .directory = parent,
                .node = child,
                .is_directory = true,
                .text = .from(entry.name),
                .on_disk = true,
                .live = true,
                .touched = false,
                .id = self.next_id(),
            });
        } else return error.InputOutput; // Not a directory this model is meant for.
    }

    /// Counts one change that is about to happen; false when the power is already off, and then
    /// it must not happen.
    pub fn admit(self: *Disk) bool {
        assert(self.calls < std.math.maxInt(u32));
        if (self.is_off()) return false;
        self.calls += 1;
        assert(self.calls >= 1);
        return !self.is_off();
    }

    /// The first `written` bytes of `header` and then `data` were written at `offset`.
    pub fn wrote(
        self: *Disk,
        inode: Io.File.INode,
        offset: u64,
        header: []const u8,
        data: []const []const u8,
        written: usize,
    ) void {
        assert(offset + written <= file_bytes_max);
        if (written == 0) return;
        const node = self.find_node(inode) orelse return;
        const copy = self.gpa.alloc(u8, written) catch return self.starve();
        var filled: usize = gather(copy, 0, header);
        for (data) |piece| filled += gather(copy, filled, piece);
        assert(filled == written); // `File.writePositionalAll` never repeats a piece.
        const change: Change = .{ .write = .{ .offset = offset, .bytes = copy } };
        node.changes.append(self.gpa, change) catch {
            self.gpa.free(copy);
            self.starve();
        };
    }

    /// The file's length was set to `length`.
    pub fn resized(self: *Disk, inode: Io.File.INode, length: u64) void {
        assert(length <= file_bytes_max);
        assert(self.nodes.items.len <= std.math.maxInt(u32));
        const node = self.find_node(inode) orelse return;
        node.changes.append(self.gpa, .{ .resize = length }) catch self.starve();
    }

    /// A sync of the file or directory `inode` returned.
    pub fn synced(self: *Disk, inode: Io.File.INode) void {
        assert(!self.is_off());
        if (self.find_directory(inode)) |index| return self.synced_directory(index);
        const node = self.find_node(inode) orelse return;
        for (node.changes.items) |change| apply(self.gpa, node, change) catch self.starve();
        clear_changes(self.gpa, node);
        assert(node.changes.items.len == 0);
    }

    fn synced_directory(self: *Disk, directory: u32) void {
        assert(directory < self.directories.items.len);
        var kept: u32 = 0;
        for (self.names.items) |name| {
            var settled = name;
            if (name.directory == directory) {
                settled.on_disk = name.live;
                settled.touched = false;
                if (!name.live) continue; // Gone for good.
            }
            self.names.items[kept] = settled;
            kept += 1;
        }
        assert(kept <= self.names.items.len);
        self.names.shrinkRetainingCapacity(kept);
    }

    /// A sync of the file or directory `inode` failed: what a file had not synced is lost for good.
    pub fn sync_failed(self: *Disk, inode: Io.File.INode) void {
        assert(self.nodes.items.len <= std.math.maxInt(u32));
        if (self.find_directory(inode) != null) return; // Its names stay as uncertain as before.
        const node = self.find_node(inode) orelse return;
        clear_changes(self.gpa, node);
        assert(node.changes.items.len == 0);
    }

    /// The directory `name` was created in directory `dir`.
    pub fn created_dir(
        self: *Disk,
        dir: Io.File.INode,
        name: []const u8,
        inode: Io.File.INode,
    ) void {
        assert(name.len >= 1);
        const parent = self.find_directory(dir) orelse return;
        assert(self.find_name(parent, name) == null);
        const index: u32 = @intCast(self.directories.items.len);
        const path = join(self.directories.items[parent].path.slice(), name);
        const fresh: Directory = .{ .inode = inode, .path = path, .parent = parent };
        self.directories.append(self.gpa, fresh) catch return self.starve();
        self.names.append(self.gpa, .{
            .directory = parent,
            .node = index,
            .is_directory = true,
            .text = .from(name),
            .on_disk = false,
            .live = true,
            .touched = true,
            .id = self.next_id(),
        }) catch self.starve();
    }

    /// `name` was created in directory `dir` (or opened, when it is there already).
    pub fn created(self: *Disk, dir: Io.File.INode, name: []const u8, inode: Io.File.INode) void {
        assert(name.len >= 1);
        assert(name.len <= name_len_max);
        const directory = self.find_directory(dir) orelse return;
        if (self.find_name(directory, name) != null) return;
        const node: u32 = @intCast(self.nodes.items.len);
        const fresh: Node = .{ .inode = inode, .durable = .empty, .changes = .empty };
        self.nodes.append(self.gpa, fresh) catch return self.starve();
        self.names.append(self.gpa, .{
            .directory = directory,
            .node = node,
            .text = .from(name),
            .on_disk = false,
            .live = true,
            .touched = true,
            .id = self.next_id(),
        }) catch self.starve();
    }

    /// `name`, a file or an empty directory, was deleted from directory `dir`.
    pub fn deleted(self: *Disk, dir: Io.File.INode, name: []const u8) void {
        assert(name.len >= 1);
        assert(name.len <= name_len_max);
        const directory = self.find_directory(dir) orelse return;
        const index = self.find_name(directory, name) orelse return;
        const entry = &self.names.items[index];
        entry.live = false;
        entry.touched = true;
        if (entry.is_directory) self.directories.items[entry.node].live = false;
    }

    /// The file `old_name` of directory `old` was renamed to `name` in directory `dir`.
    pub fn renamed(
        self: *Disk,
        old: Io.File.INode,
        old_name: []const u8,
        dir: Io.File.INode,
        name: []const u8,
    ) void {
        assert(name.len >= 1);
        assert(name.len <= name_len_max);
        const from = self.find_directory(old) orelse return;
        const to = self.find_directory(dir) orelse return;
        const source = self.find_name(from, old_name) orelse return;
        const id = self.next_id();
        const node = self.names.items[source].node;
        assert(!self.names.items[source].is_directory);
        for ([_]?u32{ source, self.find_name(to, name) }) |index| {
            const entry = &self.names.items[index orelse continue];
            assert(!entry.is_directory);
            entry.live = false;
            entry.touched = true;
            entry.gone_with = id;
        }
        self.names.append(self.gpa, .{
            .directory = to,
            .node = node,
            .text = .from(name),
            .on_disk = false,
            .live = true,
            .touched = true,
            .id = id,
        }) catch self.starve();
    }

    fn next_id(self: *Disk) u32 {
        assert(self.names_count < std.math.maxInt(u32));
        defer self.names_count += 1;
        return self.names_count;
    }

    /// Writes one outcome of a cut at this point under `out`, one subdirectory per adopted
    /// directory. The model does not change, so another call gives another outcome.
    pub fn survive(self: *Disk, io: Io, out: Io.Dir, loss: Loss) SurviveError!void {
        assert(self.directories.items.len >= 1);
        assert(self.names.items.len <= std.math.maxInt(u32));
        if (self.out_of_memory) return error.OutOfMemory;
        const kept = try self.gpa.alloc(bool, self.directories.items.len);
        defer self.gpa.free(kept);
        const fates = try self.gpa.alloc(Fate, self.names.items.len);
        defer self.gpa.free(fates);

        self.choose_directories(kept, loss);
        self.choose_files(fates, loss);
        for (self.directories.items, kept) |*directory, is_kept| {
            if (!is_kept) continue;
            out.createDirPath(io, directory.path.slice()) catch return error.InputOutput;
        }
        for (self.names.items, fates) |*name, fate| {
            if (name.is_directory or fate != .there or !kept[name.directory]) continue;
            const path = self.directories.items[name.directory].path.slice();
            const faced = loss_at(loss, path);
            const node = &self.nodes.items[name.node];
            const bytes = try image(self.gpa, node, faced);
            defer self.gpa.free(bytes.all);

            var dir = out.openDir(io, path, .{}) catch return error.InputOutput;
            defer dir.close(io);

            const data = bytes.all[0..bytes.len];
            dir.writeFile(io, .{ .sub_path = name.text.slice(), .data = data }) catch {
                return error.InputOutput;
            };
        }
    }

    fn choose_files(self: *const Disk, fates: []Fate, loss: Loss) void {
        assert(fates.len == self.names.items.len);
        const names = self.names.items;
        assert(names.len <= self.names_count);
        // A name is newer than those that are gone with it.
        for (0..names.len) |count| {
            const index = names.len - 1 - count;
            const name = &names[index];
            const path = self.directories.items[name.directory].path.slice();
            fates[index] = if (is_renamed(names, fates, index))
                .gone
            else
                fate_of(name, loss_at(loss, path));
        }
    }

    fn is_renamed(names: []const Name, fates: []const Fate, index: usize) bool {
        const id = names[index].gone_with orelse return false;
        assert(id > names[index].id);
        for (names[index + 1 ..], fates[index + 1 ..]) |*newer, fate| {
            if (newer.id == id) return fate != .never;
        }
        return true; // That name has been deleted since, for good.
    }

    /// Which directories are there after the cut. Of two with the same path the newer one is, which
    /// was created after the older had been deleted.
    fn choose_directories(self: *const Disk, kept: []bool, loss: Loss) void {
        assert(kept.len == self.directories.items.len);
        @memset(kept, true);
        for (self.directories.items, kept, 0..) |*directory, *is_kept, index| {
            const parent = directory.parent orelse continue;
            assert(parent < index);
            const faced = loss_at(loss, self.directories.items[parent].path.slice());
            is_kept.* = kept[parent] and for (self.names.items) |*name| {
                if (!name.is_directory or name.node != index) continue;
                break name_survives(name, faced);
            } else false; // Deleted, and the deletion synced.
            if (!is_kept.*) continue;
            for (self.directories.items[0..index], kept[0..index]) |*older, *older_kept| {
                if (std.mem.eql(u8, older.path.slice(), directory.path.slice())) {
                    older_kept.* = false;
                }
            }
        }
    }

    /// The newest node with this inode: a number may be reused after a delete.
    fn find_node(self: *Disk, inode: Io.File.INode) ?*Node {
        assert(self.nodes.items.len <= std.math.maxInt(u32));
        var index = self.nodes.items.len;
        for (0..self.nodes.items.len) |_| {
            index -= 1;
            if (self.nodes.items[index].inode == inode) return &self.nodes.items[index];
        }
        assert(index == 0);
        return null;
    }

    fn find_directory(self: *const Disk, inode: Io.File.INode) ?u32 {
        assert(self.directories.items.len <= std.math.maxInt(u32));
        for (self.directories.items, 0..) |directory, index| {
            if (directory.inode != inode or !directory.live) continue;
            assert(directory.path.len >= 1);
            return @intCast(index);
        }
        return null;
    }

    fn find_name(self: *const Disk, directory: u32, name: []const u8) ?u32 {
        assert(directory < self.directories.items.len);
        assert(name.len >= 1);
        for (self.names.items, 0..) |*entry, index| {
            if (entry.directory != directory or !entry.live) continue;
            if (std.mem.eql(u8, entry.text.slice(), name)) return @intCast(index);
        }
        return null;
    }

    fn starve(self: *Disk) void {
        assert(self.calls >= 1);
        self.out_of_memory = true;
        assert(self.out_of_memory);
    }
};

/// Copies as much of `piece` as fits at `into[at..]`; returns how much that was.
fn gather(into: []u8, at: usize, piece: []const u8) usize {
    assert(at <= into.len);
    const count = @min(piece.len, into.len - at);
    @memcpy(into[at..][0..count], piece[0..count]);
    assert(at + count <= into.len);
    return count;
}

fn clear_changes(gpa: Allocator, node: *Node) void {
    assert(node.changes.items.len <= std.math.maxInt(u32));
    for (node.changes.items) |change| switch (change) {
        .write => |write| gpa.free(write.bytes),
        .resize => {},
    };
    node.changes.clearRetainingCapacity();
    assert(node.changes.items.len == 0);
}

/// Makes `change` part of the durable bytes of `node`.
fn apply(gpa: Allocator, node: *Node, change: Change) Allocator.Error!void {
    assert(node.durable.items.len <= file_bytes_max);
    const length = length_after(node.durable.items.len, change);
    const before = node.durable.items.len;
    try node.durable.resize(gpa, @intCast(length));
    if (length > before) @memset(node.durable.items[before..], 0);
    switch (change) {
        .write => |write| {
            @memcpy(node.durable.items[@intCast(write.offset)..][0..write.bytes.len], write.bytes);
        },
        .resize => {},
    }
    assert(node.durable.items.len == length);
}

fn length_after(length: u64, change: Change) u64 {
    assert(length <= file_bytes_max);
    const after = switch (change) {
        .write => |write| @max(length, write.offset + write.bytes.len),
        .resize => |resize| resize,
    };
    assert(after <= file_bytes_max);
    return after;
}

fn join(path: []const u8, name: []const u8) Text {
    assert(path.len >= 1);
    var buffer: [name_len_max]u8 = undefined;
    const joined = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ path, name }) catch {
        @panic("a path is longer than the disk model takes");
    };
    assert(joined.len > name.len);
    return .from(joined);
}

/// What the changes in the directory `path` face.
fn loss_at(loss: Loss, path: []const u8) Loss {
    assert(path.len >= 1);
    const only = switch (loss) {
        .everything, .nothing => return loss,
        .random => |chance| chance.only orelse return loss,
    };
    assert(only.len >= 1);
    return if (std.mem.eql(u8, only, path)) loss else .nothing;
}

fn name_survives(name: *const Name, loss: Loss) bool {
    assert(name.text.len >= 1);
    if (!name.touched) {
        assert(name.on_disk == name.live);
        return name.on_disk;
    }
    return switch (loss) {
        .everything => name.on_disk,
        .nothing => name.live,
        .random => |chance| chance.source.boolean(),
    };
}

/// What a cut has made of the name of a file: it had not come yet, or it was gone again.
const Fate = enum { never, there, gone };

/// Of a name that no rename has taken away.
fn fate_of(name: *const Name, loss: Loss) Fate {
    assert(name.text.len >= 1);
    if (!name.touched) return .there;
    assert(!(name.on_disk and name.live));
    // Only a rename has touched it, and that did not get through.
    if (name.on_disk and name.gone_with != null) return .there;
    return switch (loss) {
        .everything => if (name.on_disk) .there else .never,
        .nothing => if (name.live) .there else .gone,
        .random => |chance| if (chance.source.boolean())
            .there
        else if (name.live or name.gone_with != null)
            .never
        else if (name.on_disk or chance.source.boolean())
            .gone
        else
            .never,
    };
}

/// `all[0..len]` is the file.
const Image = struct { all: []u8, len: u32 };

/// The bytes of `node` after a cut: each sector takes the changes before its own cutoff.
fn image(gpa: Allocator, node: *const Node, loss: Loss) Allocator.Error!Image {
    const changes = node.changes.items;
    const durable = node.durable.items;
    assert(durable.len <= file_bytes_max);
    const length_cut = pick_cut(loss, changes.len, .any);
    var length: u64 = durable.len;
    var length_max: u64 = durable.len;
    var length_kept: u64 = durable.len;
    for (changes, 0..) |change, index| {
        length = length_after(length, change);
        length_max = @max(length_max, length);
        if (index < length_cut) length_kept = length;
    }
    const all = try gpa.alloc(u8, @intCast(length_max));
    errdefer gpa.free(all);

    @memset(all, 0);
    @memcpy(all[0..durable.len], durable);
    const sectors: usize = @intCast(@divFloor(length_max + sector_size - 1, sector_size));
    const cuts = try gpa.alloc(u32, sectors);
    defer gpa.free(cuts);

    const spread = pick_spread(loss);
    for (cuts, 0..) |*cut, sector| {
        cut.* = pick_cut(loss, changes.len, spread);
        if (cut.* == 0) stale_fill(all, sector, durable.len, loss);
    }
    for (changes, 0..) |change, index| image_apply(all, cuts, @intCast(index), change);
    assert(length_kept <= length_max);
    return .{ .all = all, .len = @intCast(length_kept) };
}

/// A sector past the durable end that never got through may show old bytes of the medium.
fn stale_fill(all: []u8, sector: usize, durable_len: usize, loss: Loss) void {
    const start = sector * sector_size;
    assert(start < all.len);
    assert(durable_len <= all.len);
    if (start < durable_len) return;
    switch (loss) {
        .everything, .nothing => {},
        .random => |chance| {
            if (!chance.stale) return;
            chance.source.bytes(all[start..@min(all.len, start + sector_size)]);
        },
    }
}

/// Applies change number `index` to every sector whose cutoff lies past it.
fn image_apply(all: []u8, cuts: []const u32, index: u32, change: Change) void {
    assert(cuts.len * sector_size >= all.len);
    const range: struct { from: u64, to: u64 } = switch (change) {
        .write => |write| .{ .from = write.offset, .to = write.offset + write.bytes.len },
        .resize => |length| .{ .from = length, .to = @max(length, all.len) }, // Cut off: zeros.
    };
    assert(range.from <= range.to);
    var at = range.from;
    for (0..cuts.len + 1) |_| {
        if (at >= range.to) break;
        const sector: usize = @intCast(@divFloor(at, sector_size));
        const end = @min(range.to, (@as(u64, sector) + 1) * sector_size);
        if (cuts[sector] > index) {
            const target = all[@intCast(at)..@intCast(end)];
            switch (change) {
                .write => |write| {
                    @memcpy(target, write.bytes[@intCast(at - write.offset)..][0..target.len]);
                },
                .resize => @memset(target, 0),
            }
        }
        at = end;
    }
    assert(at >= range.to);
}

/// How the sectors of one file fare: any version each, or mostly the newest or the oldest one.
const Spread = enum { any, newest_or_oldest, mostly_newest, mostly_oldest };

fn pick_spread(loss: Loss) Spread {
    assert(@typeInfo(Spread).@"enum".field_names.len == 4);
    return switch (loss) {
        .everything, .nothing => .any,
        .random => |chance| chance.source.enumValue(Spread),
    };
}

/// How many of `count` changes, oldest first, one sector (or the length) has seen.
fn pick_cut(loss: Loss, count: usize, spread: Spread) u32 {
    assert(count <= std.math.maxInt(u32));
    const all: u32 = @intCast(count);
    assert(all == count);
    const source = switch (loss) {
        .everything => return 0,
        .nothing => return all,
        .random => |chance| chance.source,
    };
    const newest = switch (spread) {
        .any => return source.uintAtMost(u32, all),
        .newest_or_oldest => source.boolean(),
        .mostly_newest => source.uintLessThan(u32, 8) != 0,
        .mostly_oldest => source.uintLessThan(u32, 8) == 0,
    };
    return if (newest) all else 0;
}

test {
    _ = @import("power_cut_test.zig"); // Contract tests live in their own file.
}
