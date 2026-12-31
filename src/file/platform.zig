//! strata.file.platform — OS-specific durability primitives behind `file.File`. This is the only
//! file in the library allowed to branch on `builtin.os.tag` (PRD 4.2); callers see one shape.
//!
//! Allocation contract: none. Every function is a bounded sequence of syscalls over an
//! `Io.File` handle; interrupted calls (`EINTR`) are retried at most `intr_retries_max` times.
//!
//! - `sync_data`: Linux `fdatasync(2)`; every other OS falls back to `Io.File.sync`.
//! - `sync_full`: macOS/darwin `fcntl(F_FULLFSYNC)` (std's fsync does not flush the drive
//!   cache there). Only a filesystem that does not support it (`NOTSUP`, `OPNOTSUPP`, `NOTTY`,
//!   `INVAL`, `NODEV`) downgrades to `Io.File.sync`; real failures (`EIO`, `ENOSPC`, ...) are
//!   returned, never swallowed. Every other OS uses `Io.File.sync`.
//! - `sync_dir`: `fsync(2)` of a directory handle, which makes the names created, deleted or
//!   renamed in it durable (ADR-0003 section 2 and open question 4); a no-op on Windows, where
//!   NTFS journals metadata and a directory handle cannot be flushed. `sync_parent` does it for the
//!   directory that has a name.
//! - `reserve`: best-effort block reservation (Linux `fallocate(2)` with `KEEP_SIZE`, darwin
//!   `F_PREALLOCATE`), only for growth beyond the current length. An unsupported filesystem
//!   or OS is not an error; running out of space is.
//!
//! Raw syscalls here are not cancelation points except `sync_data`, which checks cancelation
//! once up front; `fdatasync` itself bypasses `Io`. `error.Canceled` otherwise comes only from
//! the `Io.File.sync` fallbacks, which already propagate it.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;

const is_linux = builtin.os.tag == .linux;
const is_darwin = builtin.os.tag.isDarwin();
const is_windows = builtin.os.tag == .windows;

/// Bound on consecutive `EINTR` results before a primitive gives up on retrying.
const intr_retries_max: u32 = 16;

const offset_max = @import("file.zig").offset_max;

// `<fcntl.h>` on darwin: `fstore.fst_flags` and `fst_posmode` values (std.c.F has the commands).
const f_allocatecontig: u32 = 0x2;
const f_allocateall: u32 = 0x4;
const f_peofposmode: i32 = 3;

/// `struct fstore` from `<fcntl.h>` (the `F_PREALLOCATE` argument).
const Fstore = extern struct {
    flags: u32,
    posmode: i32,
    offset: i64,
    length: i64,
    bytesalloc: i64,
};

comptime {
    assert(@sizeOf(Fstore) == 32);
    assert(@offsetOf(Fstore, "length") == 16);
    assert(@offsetOf(Fstore, "bytesalloc") == 24);
}

/// Errors `reserve` surfaces; everything else about reservation is silently best-effort.
pub const ReserveError = error{
    NoSpaceLeft,
    AccessDenied,
    PermissionDenied,
    FileTooBig,
    InputOutput,
};

/// False for the value that the OS gives instead of a file or directory it could not open. A handle
/// is a number on POSIX and a pointer on Windows, so nobody else compares it with anything.
pub fn is_open(handle: Io.File.Handle) bool {
    comptime assert(Io.File.Handle == Io.Dir.Handle);
    if (comptime is_windows) return handle != std.os.windows.INVALID_HANDLE_VALUE;
    comptime assert(@typeInfo(Io.File.Handle).int.signedness == .signed);
    return handle >= 0 or handle == Io.Dir.cwd().handle;
}

/// `fdatasync` where the OS has it (Linux); `Io.File.sync` elsewhere.
pub fn sync_data(io: Io, handle: Io.File) Io.File.SyncError!void {
    comptime assert(intr_retries_max > 0);
    if (comptime !is_linux) {
        return handle.sync(io);
    } else {
        assert(handle.handle >= 0);
        try io.checkCancel(); // The raw syscall below is not a cancelation point.
        for (0..intr_retries_max) |_| {
            const errno = linux.errno(linux.fdatasync(handle.handle));
            switch (errno) {
                .SUCCESS => return,
                .INTR => continue,
                .IO => return error.InputOutput,
                .NOSPC => return error.NoSpaceLeft,
                .DQUOT => return error.DiskQuota,
                else => return posix.unexpectedErrno(errno),
            }
        }
        // Interrupted every time: `Io.File.sync` retries with cancelation checks.
        return handle.sync(io);
    }
}

/// `F_FULLFSYNC` on darwin, downgrading to `Io.File.sync` only where the filesystem does not
/// support it; `Io.File.sync` elsewhere.
pub fn sync_full(io: Io, handle: Io.File) Io.File.SyncError!void {
    comptime assert(intr_retries_max > 0);
    if (comptime is_darwin) {
        assert(handle.handle >= 0);
        for (0..intr_retries_max) |_| {
            const result = std.c.fcntl(handle.handle, std.c.F.FULLFSYNC, @as(c_int, 0));
            const errno = posix.errno(result);
            switch (errno) {
                .SUCCESS => return,
                .INTR => continue,
                // Filesystem without F_FULLFSYNC (network, FUSE, some images): plain fsync.
                .OPNOTSUPP, .NOTTY, .INVAL, .NODEV => return handle.sync(io),
                .IO => return error.InputOutput,
                .NOSPC => return error.NoSpaceLeft,
                .DQUOT => return error.DiskQuota,
                else => return posix.unexpectedErrno(errno),
            }
        }
    }
    // Non-darwin, or interrupted every time: `Io.File.sync` retries with cancelation checks.
    return handle.sync(io);
}

/// Makes the directory entries of `dir` durable: every file created or deleted in it before
/// this call survives a crash after it returns (`File.sync` flushes contents, not names). The
/// handle is `dir`'s own descriptor, which is never closed or modified here. A no-op on
/// Windows. The caller applies its `SyncPolicy` (`.none` skips this call).
pub fn sync_dir(io: Io, dir: Io.Dir) Io.File.SyncError!void {
    if (comptime is_windows) return;
    assert(is_open(dir.handle));
    if (!can_sync(dir)) return sync_parent(io, dir, "./.");
    const as_file: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    assert(as_file.handle == dir.handle);
    try as_file.sync(io);
}

/// `sync_dir` for the directory that has the last name of `sub_path`, which starts in `dir`.
pub fn sync_parent(io: Io, dir: Io.Dir, sub_path: []const u8) Io.File.SyncError!void {
    if (comptime is_windows) return;
    assert(sub_path.len >= 1);
    const parent = std.fs.path.dirname(sub_path) orelse return sync_dir(io, dir);
    const opened = dir.openDir(io, parent, .{ .iterate = true }) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        else => error.InputOutput,
    };
    defer opened.close(io);
    assert(can_sync(opened));
    try sync_dir(io, opened);
}

/// The current directory has no handle of its own, and on Linux a directory that was opened without
/// `iterate` has one that stands for its place alone. Names can be made in both, but `fsync` needs
/// a handle that can read.
fn can_sync(dir: Io.Dir) bool {
    comptime assert(!is_windows);
    assert(is_open(dir.handle));
    if (dir.handle == Io.Dir.cwd().handle) return false;
    if (comptime !is_linux) return true;
    const flags = linux.fcntl(dir.handle, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS) return true; // Let `fsync` say what is wrong.
    const opened: linux.O = @bitCast(@as(u32, @intCast(flags)));
    return !opened.PATH;
}

/// Reserves blocks so the file can hold `len` bytes beyond `length_now`. Never changes the
/// visible length: the caller sets it afterwards. `length_now` is the current length; there is
/// nothing to reserve when `len <= length_now`. A handle not open for writing fails with
/// `error.AccessDenied` on the OSes that reserve.
pub fn reserve(handle: Io.File, length_now: u64, len: u64) ReserveError!void {
    assert(len <= offset_max);
    assert(length_now <= offset_max);
    if (len <= length_now) return; // No growth: nothing to reserve (also covers len == 0).
    if (comptime is_linux) {
        return reserve_linux(handle, length_now, len);
    } else if (comptime is_darwin) {
        return reserve_darwin(handle, length_now, len);
    }
    // Other OSes: nothing to reserve; `setLength` extends and any shortage surfaces there.
}

/// `FALLOC_FL_KEEP_SIZE`: reserve blocks without touching the file length.
const falloc_keep_size: i32 = 1;

fn reserve_linux(handle: Io.File, length_now: u64, len: u64) ReserveError!void {
    assert(len > length_now);
    assert(len <= offset_max);
    const grow: i64 = @intCast(len - length_now);
    for (0..intr_retries_max) |_| {
        const result = linux.fallocate(handle.handle, falloc_keep_size, @intCast(length_now), grow);
        const errno = linux.errno(result);
        switch (errno) {
            .SUCCESS => return,
            .INTR => continue,
            .NOSPC, .DQUOT => return error.NoSpaceLeft,
            .BADF => return error.AccessDenied, // Not open for writing.
            .FBIG => return error.FileTooBig,
            .IO => return error.InputOutput,
            .PERM => return error.PermissionDenied,
            // INVAL, OPNOTSUPP, NODEV, NOSYS, ...: no reservation here; `setLength` extends.
            else => return,
        }
    }
}

fn reserve_darwin(handle: Io.File, length_now: u64, len: u64) ReserveError!void {
    assert(len > length_now);
    assert(len <= offset_max);

    // Contiguous first, then any layout: contiguity is a preference, not a requirement.
    const flag_sets = [_]u32{ f_allocatecontig | f_allocateall, f_allocateall };
    var last: posix.E = .SUCCESS;
    for (flag_sets) |flags| {
        var store: Fstore = .{
            .flags = flags,
            .posmode = f_peofposmode,
            .offset = 0,
            .length = @intCast(len - length_now),
            .bytesalloc = 0,
        };
        last = fcntl_prealloc(handle.handle, &store);
        if (last == .SUCCESS or last == .BADF) break;
    }
    switch (last) {
        .SUCCESS => {},
        .BADF => return error.AccessDenied, // Not open for writing.
        .NOSPC, .DQUOT => return error.NoSpaceLeft,
        .FBIG => return error.FileTooBig,
        .IO => return error.InputOutput,
        .PERM => return error.PermissionDenied,
        else => {}, // ENOTSUP and friends: no reservation here; `setLength` extends.
    }
}

fn fcntl_prealloc(fd: posix.fd_t, store: *Fstore) posix.E {
    assert(fd >= 0);
    assert(store.length > 0);
    for (0..intr_retries_max) |_| {
        const errno = posix.errno(std.c.fcntl(fd, std.c.F.PREALLOCATE, store));
        if (errno != .INTR) return errno;
    }
    return .INTR;
}
