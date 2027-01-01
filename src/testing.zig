//! strata.testing — Crash-injection harness (torn writes, truncation at arbitrary
//! offsets), differential model.
//!
//! Files (see docs/PRD.md):
//!   - `testing/crash.zig` (landed: crash sink with truncate and torn cuts, and the
//!     truncation-point enumerator; simulated cuts are a floor, not a proof of power-loss
//!     safety, since reordered or partially flushed sectors are `power_cut.zig`'s)
//!   - `testing/fault_io.zig` (landed: fault-injecting `std.Io` wrapper for positional reads
//!     and writes: short, zero, canceled; and failing syncs)
//!   - `testing/durable.zig` (landed: undo log behind `FaultIo`'s durable mode; `crash()` reverts
//!     every write not yet synced; file creation, deletion and directory entries not modeled)
//!   - `testing/power_cut.zig` (landed: model of what a disk may hold after a power cut, behind
//!     `FaultIo`'s `Plan.disk`: each 512 B sector, length and name since the last sync survives
//!     on its own; the cut falls at a chosen change)
//!   - `testing/truncation_matrix_test.zig` (landed, test-only: every truncation and torn cut
//!     of a real `wal.frame` must decode to a typed error, never to a damaged payload)
//!   - `testing/page_matrix_test.zig` (landed, test-only: the same sweep over the real page
//!     codec, `PageManager.read` and `PageManager.open` at all eight page sizes)
//!   - `testing/wal_recovery_test.zig` (+ `wal_recovery_fixtures.zig`; landed, test-only: seeded
//!     crash-recovery property over the real WAL writer, pool, checkpoint and redo at three
//!     page sizes, with `FaultIo` stops and `CrashSink` tail cuts)
//!   - `testing/btree_model_test.zig` (+ `btree_model_fixtures.zig`; landed, test-only: seeded
//!     B+Tree op streams against a sorted-array model, unlogged and logged with crash replay)
//!   - `testing/kv_model_test.zig` (+ `kv_model_fixtures.zig`; landed, test-only: seeded `kv.Db`
//!     op streams (put, delete, batch, scan, checkpoint, reopen) crashed through the durable
//!     `FaultIo` at three page sizes; recovery must equal the model, an in-flight op whole or not)
//!   - `testing/kv_power_test.zig` (+ `kv_power_fixtures.zig`; landed, test-only: `kv.Db` over the
//!     power cut model: scripts cut at every change, the process killed and restarted before the
//!     cut, seeded random rounds; every disk must open, hold what was acknowledged, take writes)
//!   - `testing/model.zig` (planned)
//!
//! Status: crash, fault_io and power_cut have landed; model is added as its PRD phase lands.
//! crash and fault_io do not allocate after `init`; power_cut does.

const std = @import("std");

pub const crash = @import("testing/crash.zig");
pub const fault_io = @import("testing/fault_io.zig");
pub const power_cut = @import("testing/power_cut.zig");

test {
    _ = @import("testing/crash_test.zig");
    _ = @import("testing/fault_io_test.zig");
    _ = @import("testing/durable_test.zig");
    _ = @import("testing/power_cut_test.zig");
    _ = @import("testing/truncation_matrix_test.zig");
    _ = @import("testing/page_matrix_test.zig");
    _ = @import("testing/wal_recovery_test.zig");
    _ = @import("testing/btree_model_test.zig");
    _ = @import("testing/kv_model_test.zig");
    _ = @import("testing/copy_power_test.zig");
    _ = @import("testing/create_power_test.zig");
    _ = @import("testing/kv_power_test.zig");
    _ = @import("testing/log_power_test.zig");
    _ = @import("testing/store_power_test.zig");
    _ = @import("testing/store_group_power_test.zig");
    _ = @import("testing/store_propose_power_test.zig");
    _ = @import("testing/store_sync_power_test.zig");
    _ = @import("testing/store_group_threads_test.zig");
    _ = @import("testing/store_propose_threads_test.zig");
    _ = @import("testing/store_threads_test.zig");
}

test "testing: module compiles" {
    std.testing.refAllDecls(@This());
}

test "testing: tmpDir round-trip write and read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    const written = "hello strata";
    try tmp.dir.writeFile(io, .{ .sub_path = "roundtrip.txt", .data = written });

    const result = try tmp.dir.readFileAlloc(
        io,
        "roundtrip.txt",
        std.testing.allocator,
        .limited(64),
    );
    defer std.testing.allocator.free(result);

    try std.testing.expectEqualStrings(written, result);

    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.readFileAlloc(io, "missing.txt", std.testing.allocator, .limited(64)),
    );
}
