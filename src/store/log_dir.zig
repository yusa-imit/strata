//! The directory `NAME-wal` beside a page file (ADR-0006 section 3), where the log is while there
//! is something in it that the page file does not have yet.
//!
//! When page 0 names no log, a directory that is there all the same is one of two things. It is
//! what a crash left of our own: a log that was already written back and only partly deleted, or
//! one that had just been created and holds no frame. That can go. Or it belongs to another page
//! file, whose place this one has taken, and may hold commits that are nowhere else. That is not
//! ours to delete: it gets another name and stays. The LSNs tell them apart, because the first log
//! of every store starts at a random one and every later log starts past the one before.
//!
//! Allocation: none. Bounded by the entries of the directory.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const frame = @import("../wal/frame.zig");
const segment = @import("../wal/segment.zig");
const file = @import("../file/file.zig");

const Lsn = frame.Lsn;

pub const suffix = "-wal";
/// A log of ours ended at most this far before the next one starts: no log gets longer.
const log_bytes_max: u64 = 1 << 44;
/// Logs of others that may be set aside before somebody has to look.
const aside_count_max: u32 = 1000;
/// Bytes of a path that this file puts together.
pub const name_bytes_max: u32 = 1024;

pub const Error = file.OpenError || file.LengthError || file.ReadError || Io.Dir.OpenError ||
    Io.Dir.Iterator.Error || Io.Dir.DeleteFileError || Io.Dir.RenameError || error{NameTooLong};

/// Makes sure that no log is in the way of a new one: `name` is not there afterwards, or is an
/// empty directory. `start_lsn` is where the next log begins.
pub fn clear(io: Io, parent: Io.Dir, name: []const u8, start_lsn: Lsn) Error!void {
    assert(name.len > suffix.len);
    assert(start_lsn >= frame.lsn_first);
    var dir = parent.openDir(io, name, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        error.NotDir => return set_aside(io, parent, name), // A file of somebody else's.
        else => |other| return other,
    };
    var is_open = true;
    defer if (is_open) dir.close(io);

    if (try is_ours(io, dir, start_lsn)) {
        try delete_segments(io, dir);
        dir.close(io);
        is_open = false;
        // Something else of the user's may be in it; an empty directory is no harm either.
        parent.deleteDir(io, name) catch {};
        return;
    }
    dir.close(io);
    is_open = false;
    try set_aside(io, parent, name);
}

/// Deletes every segment in `dir`. A failure leaves some, which `clear` finds later.
pub fn delete_segments(io: Io, dir: Io.Dir) Error!void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!is_segment(entry)) continue;
        assert(entry.name.len == segment.name_size);
        assert(entry.kind == .file);
        dir.deleteFile(io, entry.name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |other| return other,
        };
    }
}

fn is_segment(entry: Io.Dir.Entry) bool {
    assert(entry.name.len >= 1);
    if (entry.kind != .file) return false;
    if (entry.name.len != segment.name_size) return false;
    const index = segment.parse_name(entry.name) catch return false;
    if (index) |number| assert(number >= 1);
    return index != null;
}

/// True when nothing in `dir` can be of any use to anyone.
fn is_ours(io: Io, dir: Io.Dir, start_lsn: Lsn) Error!bool {
    assert(start_lsn >= frame.lsn_first);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!is_segment(entry)) continue;
        const handle = try file.File.open(io, dir, entry.name, .{ .mode = .read_only });
        defer handle.close(io);

        const length = try handle.length(io);
        if (length <= segment.segment_header_size) continue; // No frame was ever in it.
        var bytes: [segment.segment_header_size]u8 = @splat(0);
        try handle.readAtAll(io, &bytes, 0);
        const index = (segment.parse_name(entry.name) catch return false) orelse continue;
        const header = segment.decode_header(&bytes, index) catch return false;
        assert(header.first_lsn >= frame.lsn_first);
        if (header.first_lsn >= start_lsn) return false;
        if (start_lsn - header.first_lsn > log_bytes_max) return false;
    }
    return true;
}

/// Gives the directory `name` the first free name `NAME-set-aside-N`.
fn set_aside(io: Io, parent: Io.Dir, name: []const u8) Error!void {
    assert(name.len > suffix.len);
    assert(aside_count_max >= 1);
    var buffer: [name_bytes_max]u8 = undefined;
    for (1..aside_count_max + 1) |number| {
        const other = std.fmt.bufPrint(&buffer, "{s}-set-aside-{d}", .{ name, number }) catch {
            return error.NameTooLong;
        };
        if (parent.access(io, other, .{})) |_| continue else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.AccessDenied,
        }
        return parent.rename(name, parent, other, io);
    }
    return error.AccessDenied;
}
