//! strata.file — Platform file I/O: sync policies (fdatasync/fsync/F_FULLFSYNC),
//! preallocate, locks.
//!
//! Files (see docs/PRD.md):
//!   - `file/file.zig` (landed: open, positional read/write, length, setLength, sync policies,
//!     preallocate, advisory locks)
//!   - `file/platform.zig` (landed: the only OS-branching file; sync, directory sync and
//!     reserve primitives)
//!
//! `file.File` owns its own typed error sets, so this module declares none.

const std = @import("std");

pub const file = @import("file/file.zig");

test "file: module compiles" {
    std.testing.refAllDecls(@This());
}
