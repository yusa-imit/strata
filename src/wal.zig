//! strata.wal — Segmented write-ahead log: frames, group-commit writer, reader,
//! checkpoint, recovery.
//!
//! Landed: `wal/frame.zig` (ADR-0003 frame codec: 17-byte header, LSN-seeded CRC32C) and
//! `wal/segment.zig` (ADR-0003 segment files: names, 24-byte header, exclusive create/open,
//! positional append) and `wal/reader.zig` (sequential read across segments with the ADR-0003
//! section 8 torn-tail rule) and `wal/writer.zig` (append, sync and rotate over the newest
//! segment; refuses a torn tail with `RecoveryRequired`; syncs the directory after creating a
//! segment) and `wal/recovery.zig` (replay into an `Apply` target; truncates a torn tail) and
//! `wal/redo.zig` (`PageRedo`, the `Apply` target that restores torn or stale pages from
//! `page_image` frames through `PageManager`) and `wal/checkpoint.zig` (`Checkpoint`: sharp
//! checkpoint with `wal_lsn` update and segment reclaim; `redo_start`: the replay start derived
//! from `wal_lsn`).
//!
//! A log may also stand alone, without a page file: `Writer` with `TailRule.synced_frames`,
//! `wal/reclaim.zig` (`Reclaim`: a checkpoint that names its start in the log itself, and the
//! deletion of the segments before it) and `Recovery.find_start`. Its records may be longer than
//! a frame: `wal/long_record.zig` writes them in parts, and `Joiner` puts them together again.
//!
//! Status: landed (plan 004, WAL format v1 per `docs/adr/0003-wal-format.md`). Group commit
//! is `Writer.commit`; its machinery lives in `wal/group_commit.zig`, which is internal.

const std = @import("std");

pub const frame = @import("wal/frame.zig");
pub const Frame = frame.Frame;
pub const segment = @import("wal/segment.zig");
pub const reader = @import("wal/reader.zig");
pub const Reader = reader.Reader;
pub const writer = @import("wal/writer.zig");
pub const Writer = writer.Writer;
pub const recovery = @import("wal/recovery.zig");
pub const Apply = recovery.Apply;
pub const Recovery = recovery.Recovery;
pub const truncate = @import("wal/truncate.zig");
pub const commit_scan = @import("wal/commit_scan.zig");
pub const CommitScan = commit_scan.CommitScan;
pub const redo = @import("wal/redo.zig");
pub const PageRedo = redo.PageRedo;
pub const long_record = @import("wal/long_record.zig");
pub const Joiner = long_record.Joiner;
pub const reclaim = @import("wal/reclaim.zig");
pub const Reclaim = reclaim.Reclaim;
pub const checkpoint = @import("wal/checkpoint.zig");
pub const Checkpoint = checkpoint.Checkpoint;

test "wal: module compiles" {
    std.testing.refAllDecls(@This());
}
