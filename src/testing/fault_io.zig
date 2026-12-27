//! strata.testing.fault_io — fault-injecting `std.Io` wrapper (plan 002).
//!
//! `FaultIo.io()` returns an `Io` with `userdata == &fio` and a vtable built from `Io.failing`
//! (every slot not listed below fails safely, or is a no-op, and never reads the `FaultIo` as
//! if it were inner state), then filled in with:
//!   - faulting hooks: `fileWritePositional`, `fileReadPositional`. From call number
//!     `after_calls` (0-based, counted per direction) each obeys the plan for its direction:
//!     capped to `short` bytes, zero bytes transferred, or `error.Canceled`. Earlier calls pass
//!     through; every call is counted.
//!   - `fileSync`: counted; from call number `sync_fail_after` (0-based, any file or directory
//!     handle) it fails with `error.InputOutput` without reaching the inner `Io`; earlier
//!     calls, and every call when it is null, forward.
//!   - forwarders to the inner `Io` with the inner userdata: `dirCreateDir`, `dirOpenDir`,
//!     `dirClose`, `dirCreateFile`, `dirOpenFile`, `dirRead` (listing), `fileClose`,
//!     `fileLength`, `fileSetLength`, `fileStat`, `fileLock`, `fileTryLock`, `fileUnlock`,
//!     `checkCancel`: everything `strata.file.File` and `kv.Db.open` use. `fileSetLength` is
//!     not recorded by the durable undo log (a resize is treated as durable at once). For
//!     `store.Store` also `dirAccess`, `dirDeleteDir`, `dirRename`, `swapCancelProtection` and
//!     the futex calls.
//!   - `dirDeleteFile` (segment reclaim): counted; from call number `delete_fail_after` it fails
//!     with `error.AccessDenied` without reaching the inner `Io`, else it forwards.
//! Any other `Io` operation through the wrapper is not supported: use the inner `Io` directly.
//!
//! Durable mode (`Plan.durable`, plan 006 item 9): a write that reaches the inner `Io` first has
//! its pre-image and the file length recorded in the caller's `Durable` undo log (`durable.zig`;
//! a full log fails the write with `error.InputOutput`); a sync that succeeds drops that file's
//! entries (a failed one keeps them); `crash()` restores what was never synced, so the files
//! hold exactly what the last syncs made durable. Limitation: only the bytes and the length of
//! files already open through the wrapper are modeled; file creation, deletion and directory
//! entries are not. Without a `Durable`, `crash()` does nothing.
//!
//! Power cut mode (`Plan.disk`): every write, resize, create, delete, sync and failed sync is told
//! to a `power_cut.Disk`, which models what a disk may hold after a cut and decides when the power
//! goes off; from then on each of them fails without reaching the inner `Io`. A sync only reaches
//! the model. Use it alone, not with `durable` or a write fault.
//!
//! Allocation: none, ever. Ownership: nothing is owned; the inner `Io` is borrowed and must
//! outlive the wrapper. The `FaultIo` is initialised in place and must not move afterwards,
//! because the wrapped `Io` points into it. Not thread-safe: counters are plain integers, so
//! drive it from one thread at a time.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const File = std.Io.File;
const Dir = std.Io.Dir;
const durable_mod = @import("durable.zig");
const power_cut = @import("power_cut.zig");

/// What a faulted positional call does.
pub const Fault = union(enum) {
    /// Pass through to the inner `Io`.
    none,
    /// Transfer at most this many bytes per call; `n >= 1`.
    short: u32,
    /// Transfer zero bytes.
    zero,
    /// Fail with `error.Canceled`.
    canceled,
};

/// Which fault applies to each direction, and from which call on.
pub const Plan = struct {
    write: Fault,
    read: Fault,
    /// Number of calls per direction (0-based count) that pass through before the fault starts.
    after_calls: u32,
    /// Syncs (0-based count, every `fileSync` of any file or directory) that pass through
    /// before every later one fails with `error.InputOutput`; null never fails a sync.
    sync_fail_after: ?u32 = null,
    /// File deletions (0-based count) that pass through before every later one fails with
    /// `error.AccessDenied` without reaching the inner `Io`; null never fails a deletion.
    delete_fail_after: ?u32 = null,
    /// Undo log for durable mode; null records nothing. Must outlive the `FaultIo`.
    durable: ?*durable_mod.Durable = null,
    /// Model of what a power cut may leave (`power_cut.zig`); null models nothing. Must outlive
    /// the `FaultIo`.
    disk: ?*power_cut.Disk = null,
};

/// A fault-injecting `Io` wrapper; see the file header for what is faulted and forwarded.
pub const FaultIo = struct {
    inner: Io,
    plan: Plan,
    write_calls: u32,
    read_calls: u32,
    sync_calls: u32,
    delete_calls: u32,
    vtable: Io.VTable,

    /// Builds the wrapper in place; counters start at zero.
    ///
    /// Precondition: `plan.write` and `plan.read` are not `.short = 0`; `target` stays at this
    /// address for as long as `io()` results are in use; `inner` outlives `target`. Only the
    /// slots named in the file header work through the wrapped `Io`; the rest are `Io.failing`.
    pub fn init(target: *FaultIo, inner: Io, plan: Plan) void {
        if (plan.write == .short) assert(plan.write.short >= 1);
        if (plan.read == .short) assert(plan.read.short >= 1);
        assert(inner.vtable != Io.failing.vtable); // Wrapping `failing` would fault nothing.
        target.* = .{
            .inner = inner,
            .plan = plan,
            .write_calls = 0,
            .read_calls = 0,
            .sync_calls = 0,
            .delete_calls = 0,
            .vtable = Io.failing.vtable.*,
        };
        target.vtable.fileWritePositional = write_positional;
        target.vtable.fileReadPositional = read_positional;
        target.vtable.dirCreateDir = forward_dir_create_dir;
        target.vtable.dirOpenDir = forward_dir_open_dir;
        target.vtable.dirClose = forward_dir_close;
        target.vtable.dirCreateFile = forward_dir_create_file;
        target.vtable.dirOpenFile = forward_dir_open_file;
        target.vtable.dirRead = forward_dir_read;
        target.vtable.dirDeleteFile = forward_dir_delete_file;
        target.vtable.fileClose = forward_file_close;
        target.vtable.fileSync = sync_file;
        target.vtable.fileLength = forward_file_length;
        target.vtable.fileSetLength = forward_file_set_length;
        target.vtable.fileStat = forward_file_stat;
        target.vtable.fileLock = forward_file_lock;
        target.vtable.fileTryLock = forward_file_try_lock;
        target.vtable.fileUnlock = forward_file_unlock;
        target.vtable.checkCancel = forward_check_cancel;
        target.vtable.futexWait = forward_futex_wait;
        target.vtable.futexWaitUncancelable = forward_futex_wait_uncancelable;
        target.vtable.futexWake = forward_futex_wake;
        target.vtable.sleep = forward_sleep;
        target.vtable.dirAccess = forward_dir_access;
        target.vtable.dirDeleteDir = forward_dir_delete_dir;
        target.vtable.dirRename = forward_dir_rename;
        target.vtable.swapCancelProtection = forward_swap_cancel_protection;
        assert(target.write_calls == 0);
        assert(target.read_calls == 0);
        assert(target.sync_calls == 0);
    }

    /// The faulting `Io`; valid while `self` stays at the same address.
    pub fn io(self: *FaultIo) Io {
        assert(self.inner.vtable != &self.vtable);
        assert(self.vtable.fileWritePositional == write_positional);
        return .{ .userdata = self, .vtable = &self.vtable };
    }

    /// Reverts every write not yet made durable by a sync (durable mode); see `Durable.restore`.
    /// Precondition: the files written through the wrapper are still open. Without a `Durable`
    /// in the plan this does nothing. Errors are those of `Durable.restore`.
    pub fn crash(self: *FaultIo) durable_mod.RestoreError!void {
        assert(self.inner.vtable != &self.vtable);
        assert(self.vtable.fileWritePositional == write_positional);
        const durable = self.plan.durable orelse return;
        return durable.restore(self.inner);
    }

    /// Asserts internal consistency: hooks installed, no self-recursion, counters sane.
    pub fn check_invariants(self: *const FaultIo) void {
        assert(self.inner.vtable != &self.vtable);
        assert(self.vtable.fileWritePositional == write_positional);
        assert(self.vtable.fileReadPositional == read_positional);
        assert(self.vtable.fileSync == sync_file);
        if (self.plan.write == .short) assert(self.plan.write.short >= 1);
        if (self.plan.read == .short) assert(self.plan.read.short >= 1);
    }
};

/// Recovers the wrapper from the userdata of the wrapped `Io`.
fn self_of(userdata: ?*anyopaque) *FaultIo {
    assert(userdata != null);
    const self: *FaultIo = @ptrCast(@alignCast(userdata));
    assert(self.inner.vtable != &self.vtable); // Forwarding to ourselves would recurse forever.
    return self;
}

/// Directory creation passes through, so a `kv.Db.open` can build its layout on a `FaultIo`.
fn forward_dir_create_dir(
    userdata: ?*anyopaque,
    dir: Dir,
    sub_path: []const u8,
    permissions: Dir.Permissions,
) Dir.CreateDirError!void {
    const self = self_of(userdata);
    assert(sub_path.len > 0);
    const inner = self.inner;
    assert(inner.vtable.dirCreateDir != forward_dir_create_dir);
    if (self.plan.disk) |disk| {
        if (!disk.admit()) return error.NoSpaceLeft;
    }
    try inner.vtable.dirCreateDir(inner.userdata, dir, sub_path, permissions);
    const disk = self.plan.disk orelse return;
    const created = dir.openDir(inner, sub_path, .{}) catch return error.Unexpected;
    defer created.close(inner);

    const parent = inode_of(inner, dir_as_file(dir));
    disk.created_dir(parent, sub_path, inode_of(inner, dir_as_file(created)));
}

fn forward_dir_access(
    userdata: ?*anyopaque,
    dir: Dir,
    sub_path: []const u8,
    options: Dir.AccessOptions,
) Dir.AccessError!void {
    const self = self_of(userdata);
    assert(sub_path.len > 0);
    assert(self.inner.vtable.dirAccess != forward_dir_access);
    return self.inner.vtable.dirAccess(self.inner.userdata, dir, sub_path, options);
}

/// Counts as a change for the disk model, not as a file deletion for the plan.
fn forward_dir_delete_dir(
    userdata: ?*anyopaque,
    dir: Dir,
    sub_path: []const u8,
) Dir.DeleteDirError!void {
    const self = self_of(userdata);
    assert(sub_path.len > 0);
    assert(self.inner.vtable.dirDeleteDir != forward_dir_delete_dir);
    if (self.plan.disk) |disk| {
        if (!disk.admit()) return error.AccessDenied;
    }
    try self.inner.vtable.dirDeleteDir(self.inner.userdata, dir, sub_path);
    if (self.plan.disk) |disk| disk.deleted(inode_of(self.inner, dir_as_file(dir)), sub_path);
}

fn forward_dir_rename(
    userdata: ?*anyopaque,
    old_dir: Dir,
    old_path: []const u8,
    new_dir: Dir,
    new_path: []const u8,
) Dir.RenameError!void {
    const self = self_of(userdata);
    assert(self.inner.vtable.dirRename != forward_dir_rename);
    const inner = self.inner;
    if (self.plan.disk) |disk| {
        if (!disk.admit()) return error.AccessDenied;
    }
    try inner.vtable.dirRename(inner.userdata, old_dir, old_path, new_dir, new_path);
    const disk = self.plan.disk orelse return;
    const from = inode_of(inner, dir_as_file(old_dir));
    disk.renamed(from, old_path, inode_of(inner, dir_as_file(new_dir)), new_path);
}

fn forward_dir_open_dir(
    userdata: ?*anyopaque,
    dir: Dir,
    sub_path: []const u8,
    options: Dir.OpenOptions,
) Dir.OpenError!Dir {
    const self = self_of(userdata);
    assert(sub_path.len > 0);
    assert(self.inner.vtable.dirOpenDir != forward_dir_open_dir);
    return self.inner.vtable.dirOpenDir(self.inner.userdata, dir, sub_path, options);
}

fn forward_dir_close(userdata: ?*anyopaque, dirs: []const Dir) void {
    const self = self_of(userdata);
    assert(dirs.len > 0);
    assert(self.inner.vtable.dirClose != forward_dir_close);
    self.inner.vtable.dirClose(self.inner.userdata, dirs);
}

fn forward_dir_create_file(
    userdata: ?*anyopaque,
    dir: Dir,
    sub_path: []const u8,
    options: Dir.CreateFileOptions,
) File.OpenError!File {
    const self = self_of(userdata);
    assert(sub_path.len > 0);
    if (self.plan.disk) |disk| {
        if (!disk.admit()) return error.NoSpaceLeft;
    }
    const file = try self.inner.vtable.dirCreateFile(self.inner.userdata, dir, sub_path, options);
    if (self.plan.disk) |disk| {
        const inode = inode_of(self.inner, file);
        disk.created(inode_of(self.inner, dir_as_file(dir)), sub_path, inode);
        if (options.truncate) disk.resized(inode, 0);
    }
    return file;
}

fn forward_dir_open_file(
    userdata: ?*anyopaque,
    dir: Dir,
    sub_path: []const u8,
    options: Dir.OpenFileOptions,
) File.OpenError!File {
    const self = self_of(userdata);
    assert(sub_path.len > 0);
    return self.inner.vtable.dirOpenFile(self.inner.userdata, dir, sub_path, options);
}

/// Directory listing (`Dir.iterate`) passes through, so a `Writer.init` can run on a `FaultIo`.
fn forward_dir_read(
    userdata: ?*anyopaque,
    reader: *Dir.Reader,
    buffer: []Dir.Entry,
) Dir.Reader.Error!usize {
    const self = self_of(userdata);
    assert(buffer.len > 0);
    assert(self.inner.vtable.dirRead != forward_dir_read);
    return self.inner.vtable.dirRead(self.inner.userdata, reader, buffer);
}

/// Counts one deletion (checkpoint reclaim); from `plan.delete_fail_after` on it fails with
/// `error.AccessDenied` and does not reach the inner `Io`, otherwise it forwards.
fn forward_dir_delete_file(
    userdata: ?*anyopaque,
    dir: Dir,
    sub_path: []const u8,
) Dir.DeleteFileError!void {
    const self = self_of(userdata);
    assert(sub_path.len > 0);
    assert(self.inner.vtable.dirDeleteFile != forward_dir_delete_file);
    const index = self.delete_calls;
    self.delete_calls +|= 1;
    if (self.plan.delete_fail_after) |after| {
        if (index >= after) return error.AccessDenied;
    }
    const disk = self.plan.disk orelse {
        return self.inner.vtable.dirDeleteFile(self.inner.userdata, dir, sub_path);
    };
    if (!disk.admit()) return error.AccessDenied;
    try self.inner.vtable.dirDeleteFile(self.inner.userdata, dir, sub_path);
    disk.deleted(inode_of(self.inner, dir_as_file(dir)), sub_path);
}

/// A directory handle seen as a file, which is how `file.platform.sync_dir` syncs one.
fn dir_as_file(dir: Dir) File {
    assert(@sizeOf(@TypeOf(dir.handle)) == @sizeOf(std.posix.fd_t));
    const file: File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    assert(file.handle == dir.handle);
    return file;
}

/// The identity of an open file or directory; 0, which is no file's, when `stat` fails.
fn inode_of(inner: Io, file: File) File.INode {
    assert(inner.vtable != Io.failing.vtable);
    const stat = file.stat(inner) catch return 0;
    assert(stat.kind == .file or stat.kind == .directory);
    return stat.inode;
}

fn forward_file_close(userdata: ?*anyopaque, files: []const File) void {
    const self = self_of(userdata);
    assert(files.len > 0);
    if (self.plan.durable) |durable| {
        for (files) |file| durable.note_close(file);
    }
    self.inner.vtable.fileClose(self.inner.userdata, files);
}

/// Counts one sync; from `plan.sync_fail_after` on it fails with `error.InputOutput` and does
/// not reach the inner `Io`, otherwise it forwards.
fn sync_file(userdata: ?*anyopaque, file: File) File.SyncError!void {
    const self = self_of(userdata);
    assert(self.inner.vtable.fileSync != sync_file);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    const index = self.sync_calls;
    self.sync_calls +|= 1;
    if (self.plan.sync_fail_after) |after| {
        if (index >= after) {
            if (self.plan.disk) |disk| disk.sync_failed(inode_of(self.inner, file));
            return error.InputOutput;
        }
    }
    if (self.plan.disk) |disk| { // The model alone says what is durable: no real sync.
        if (!disk.admit()) return error.InputOutput;
        return disk.synced(inode_of(self.inner, file));
    }
    try self.inner.vtable.fileSync(self.inner.userdata, file);
    if (self.plan.durable) |durable| durable.drop_file(file); // Durable now; a failure kept them.
}

fn forward_file_length(userdata: ?*anyopaque, file: File) File.LengthError!u64 {
    const self = self_of(userdata);
    assert(self.inner.vtable.fileLength != forward_file_length);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    return self.inner.vtable.fileLength(self.inner.userdata, file);
}

fn forward_file_set_length(
    userdata: ?*anyopaque,
    file: File,
    length: u64,
) File.SetLengthError!void {
    const self = self_of(userdata);
    assert(self.inner.vtable.fileSetLength != forward_file_set_length);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    if (self.plan.disk) |disk| {
        if (!disk.admit()) return error.InputOutput;
    }
    try self.inner.vtable.fileSetLength(self.inner.userdata, file, length);
    if (self.plan.disk) |disk| disk.resized(inode_of(self.inner, file), length);
}

fn forward_file_stat(userdata: ?*anyopaque, file: File) File.StatError!File.Stat {
    const self = self_of(userdata);
    assert(self.inner.vtable.fileStat != forward_file_stat);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    return self.inner.vtable.fileStat(self.inner.userdata, file);
}

fn forward_file_lock(userdata: ?*anyopaque, file: File, kind: File.Lock) File.LockError!void {
    const self = self_of(userdata);
    assert(self.inner.vtable.fileLock != forward_file_lock);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    return self.inner.vtable.fileLock(self.inner.userdata, file, kind);
}

fn forward_file_try_lock(userdata: ?*anyopaque, file: File, kind: File.Lock) File.LockError!bool {
    const self = self_of(userdata);
    assert(self.inner.vtable.fileTryLock != forward_file_try_lock);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    return self.inner.vtable.fileTryLock(self.inner.userdata, file, kind);
}

fn forward_file_unlock(userdata: ?*anyopaque, file: File) void {
    const self = self_of(userdata);
    assert(self.inner.vtable.fileUnlock != forward_file_unlock);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    self.inner.vtable.fileUnlock(self.inner.userdata, file);
}

/// `Io.failing.checkCancel` is `unreachable`, and `file.platform.sync_data` polls it on Linux
/// before its raw `fdatasync`, so the wrapper must answer with the inner `Io`'s verdict.
fn forward_check_cancel(userdata: ?*anyopaque) Io.Cancelable!void {
    const self = self_of(userdata);
    assert(self.inner.vtable.checkCancel != forward_check_cancel);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    return self.inner.vtable.checkCancel(self.inner.userdata);
}

fn forward_swap_cancel_protection(
    userdata: ?*anyopaque,
    new: Io.CancelProtection,
) Io.CancelProtection {
    const self = self_of(userdata);
    assert(self.inner.vtable.swapCancelProtection != forward_swap_cancel_protection);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    return self.inner.vtable.swapCancelProtection(self.inner.userdata, new);
}

fn forward_futex_wait(
    userdata: ?*anyopaque,
    ptr: *const u32,
    expected: u32,
    timeout: Io.Timeout,
) Io.Cancelable!void {
    const self = self_of(userdata);
    assert(self.inner.vtable.futexWait != forward_futex_wait);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    return self.inner.vtable.futexWait(self.inner.userdata, ptr, expected, timeout);
}

fn forward_futex_wait_uncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
    const self = self_of(userdata);
    assert(self.inner.vtable.futexWaitUncancelable != forward_futex_wait_uncancelable);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    self.inner.vtable.futexWaitUncancelable(self.inner.userdata, ptr, expected);
}

fn forward_futex_wake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
    const self = self_of(userdata);
    assert(self.inner.vtable.futexWake != forward_futex_wake);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    self.inner.vtable.futexWake(self.inner.userdata, ptr, max_waiters);
}

fn forward_sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    const self = self_of(userdata);
    assert(self.inner.vtable.sleep != forward_sleep);
    assert(self.inner.userdata != userdata); // Forward the inner userdata, never ours.
    return self.inner.vtable.sleep(self.inner.userdata, timeout);
}

/// Counts one call and returns the fault that applies to it: `.none` before `after_calls`.
/// The counter saturates, so a runaway test cannot overflow it.
fn fault_take(fault: Fault, calls: *u32, after_calls: u32) Fault {
    if (fault == .short) assert(fault.short >= 1);
    const index = calls.*;
    calls.* +|= 1;
    assert(calls.* > index or index == std.math.maxInt(u32)); // Saturating, never wrapping.
    if (index < after_calls) return .none;
    return fault;
}

fn write_positional(
    userdata: ?*anyopaque,
    file: File,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
    offset: u64,
) File.WritePositionalError!usize {
    const self = self_of(userdata);
    assert(self.vtable.fileWritePositional == write_positional);
    const fault = fault_take(self.plan.write, &self.write_calls, self.plan.after_calls);
    const vtable = self.inner.vtable;
    switch (fault) {
        .none => {
            try capture_pre_image(self, file, offset, write_len(header, data, splat));
            if (self.plan.disk) |disk| {
                if (!disk.admit()) return error.InputOutput;
            }
            const written = try vtable.fileWritePositional(
                self.inner.userdata,
                file,
                header,
                data,
                splat,
                offset,
            );
            if (self.plan.disk) |disk| {
                disk.wrote(inode_of(self.inner, file), offset, header, data, written);
            }
            return written;
        },
        .zero => return 0,
        .canceled => return error.Canceled,
        .short => |cap| {
            assert(self.plan.disk == null); // One fault model at a time.
            // Forward only the first non-empty piece, trimmed to the cap: a legal short write
            // that never has to split a splat.
            const piece = write_piece(header, data, splat, cap);
            if (piece.len == 0) return 0;
            try capture_pre_image(self, file, offset, piece.len);
            return vtable.fileWritePositional(
                self.inner.userdata,
                file,
                &.{},
                &.{piece},
                1,
                offset,
            );
        },
    }
}

/// Records the pre-image of a write that is about to reach the inner `Io` (durable mode only).
fn capture_pre_image(
    self: *FaultIo,
    file: File,
    offset: u64,
    len: u64,
) durable_mod.CaptureError!void {
    assert(self.inner.vtable != &self.vtable);
    const durable = self.plan.durable orelse return;
    if (len == 0) return; // Nothing is written, so nothing to undo.
    try durable.capture(self.inner, file, offset, len);
}

/// Total bytes a `fileWritePositional` call asks for; `splat == 0` omits the last element.
fn write_len(header: []const u8, data: []const []const u8, splat: usize) u64 {
    var total: u64 = header.len;
    if (data.len == 0) return total;
    for (data[0 .. data.len - 1]) |chunk| total +|= chunk.len;
    const last: u64 = data[data.len - 1].len;
    total +|= last *| splat;
    assert(total >= header.len);
    return total;
}

/// First non-empty chunk of the write (header first), at most `cap` bytes; empty if none.
/// `splat == 0` omits the last data element, as `Io.VTable.fileWritePositional` defines.
fn write_piece(header: []const u8, data: []const []const u8, splat: usize, cap: u32) []const u8 {
    assert(cap >= 1);
    if (header.len != 0) return header[0..@min(header.len, cap)];
    const used = if (splat == 0 and data.len > 0) data.len - 1 else data.len;
    assert(used <= data.len);
    for (data[0..used]) |chunk| {
        if (chunk.len != 0) return chunk[0..@min(chunk.len, cap)];
    }
    return header;
}

fn read_positional(
    userdata: ?*anyopaque,
    file: File,
    data: []const []u8,
    offset: u64,
) File.ReadPositionalError!usize {
    const self = self_of(userdata);
    assert(self.vtable.fileReadPositional == read_positional);
    const fault = fault_take(self.plan.read, &self.read_calls, self.plan.after_calls);
    const vtable = self.inner.vtable;
    switch (fault) {
        .none => return vtable.fileReadPositional(self.inner.userdata, file, data, offset),
        .zero => return 0,
        .canceled => return error.Canceled,
        .short => |cap| {
            const piece = read_piece(data, cap);
            if (piece.len == 0) return 0;
            return vtable.fileReadPositional(self.inner.userdata, file, &.{piece}, offset);
        },
    }
}

/// First non-empty buffer, at most `cap` bytes; empty if every buffer is empty.
fn read_piece(data: []const []u8, cap: u32) []u8 {
    assert(cap >= 1);
    for (data) |buffer| {
        if (buffer.len != 0) return buffer[0..@min(buffer.len, cap)];
    }
    assert(data.len == 0 or data[data.len - 1].len == 0); // Every buffer was empty.
    return &.{};
}
