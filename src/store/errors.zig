//! store error sets (ADR-0006 section 9): one explicit `Error` for every public call, and `map`,
//! the only place where the errors of the layers below (`Io`, page file, log) become store errors.
//!
//! Invariant: a lower error that a caller can act on has a name of its own here; every other one is
//! `InputOutput`. A new lower variant therefore degrades to `InputOutput` instead of breaking the
//! build.

const std = @import("std");
const assert = std.debug.assert;

pub const Error = error{
    /// Bytes on the disk that no crash leaves behind: a foreign file, a page that is not what the
    /// page that names it says, a log with damage before its end.
    Corrupted,
    ChecksumMismatch,
    /// The page file says that a log beside it holds commits, and that log is not there or belongs
    /// to another page file. Opening it without would lose them silently.
    LogMissing,
    /// `open` only: there is no such page file and `Options.create` is false.
    FileNotFound,
    /// Another process, or another `Store`, has the page file open.
    WouldBlock,
    OutOfMemory,
    /// Disk full, or `Options.page_count_max` pages in use.
    NoSpaceLeft,
    AccessDenied,
    Canceled,
    /// `begin_write` only: somebody else had the turn all the time.
    Timeout,
    /// The log has used up its LSNs, which takes `2^62` bytes.
    LsnExhausted,
    /// Every other error of the disk.
    InputOutput,
    /// A sync of the log has failed and the store could not yet be repaired (ADR-0006 section 7),
    /// or this transaction has failed before: only `rollback` is left.
    Failed,
};

/// Maps an error of a lower layer to its meaning here; see the file header for the rule.
pub fn map(err: anyerror) Error {
    assert(@errorName(err).len >= 1);
    assert(@intFromError(err) != 0);
    return switch (err) {
        error.Corrupted,
        error.TornWrite,
        error.Unwritten,
        error.UnexpectedEof,
        error.RecoveryRequired,
        => error.Corrupted,
        error.ChecksumMismatch => error.ChecksumMismatch,
        error.LogMissing => error.LogMissing,
        error.FileNotFound => error.FileNotFound,
        error.WouldBlock => error.WouldBlock,
        error.OutOfMemory => error.OutOfMemory,
        error.NoSpaceLeft,
        error.FileTooBig,
        error.DiskQuota,
        error.SegmentLimit,
        => error.NoSpaceLeft,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.AccessDenied,
        error.Canceled => error.Canceled,
        error.Timeout => error.Timeout,
        error.LsnExhausted => error.LsnExhausted,
        error.Failed => error.Failed,
        else => error.InputOutput,
    };
}

test "map: a full disk is one error, whichever layer says it" {
    try std.testing.expectEqual(error.NoSpaceLeft, map(error.DiskQuota));
    try std.testing.expectEqual(error.NoSpaceLeft, map(error.SegmentLimit));
    try std.testing.expectEqual(error.InputOutput, map(error.SystemResources));
}
