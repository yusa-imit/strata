//! Power cut tests of `kv.Db`: what the disk holds after a cut in which only part of the
//! unsynced writes got through (`power_cut.zig`), at every change of a short script and at
//! random changes of long random runs. Every such disk must open, hold every write that
//! returned, take new writes and never use a page twice (`kv_power_fixtures.zig`). The crash
//! runs of `kv_model_test.zig` lose every unsynced write at once; these lose some of them.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const fx = @import("kv_power_fixtures.zig");

const Run = fx.Run;
const Step = fx.Step;

/// Random disks checked per cut of a script and choice of what is at risk.
const script_images: u32 = 4;
const restart_images: u32 = 1;
const restart_cuts: u32 = 24;
/// Random runs per page size.
const seeds: u32 = 6;
const seed_first: u64 = 0x9e37_0001;
/// More changes than any script here makes.
const script_cuts_max: u32 = 400;
/// Log segments so short that every put starts one: a page image and a commit frame fill it.
const segment_bytes_short: u64 = 700;
const sizes = [_]u32{ 512, 4096 };

const Case = struct {
    page_size: u32,
    /// Null keeps the segment size of the fixtures.
    segment_bytes: ?u64,
    /// The directory whose changes are at risk alone in the first half of the disks.
    suspect: []const u8,
    setup: []const Step,
    body: []const Step,
};

fn init_run(run: *Run, case: Case) !void {
    assert(case.page_size >= 512);
    assert(case.body.len >= 1);
    try Run.init(run, case.page_size, 0x5c21_97 + case.page_size);
    if (case.segment_bytes) |bytes| run.ops.options.wal_segment_bytes_max = bytes;
}

/// Checks `images` disks the last script may have left, twice: with the changes to the suspect
/// at risk alone, and with all of them.
fn check_images(run: *Run, case: Case, images: u32) !void {
    assert(images >= 1);
    assert(run.base == 0);
    const random = run.ops.rng.random();
    for ([_]?[]const u8{ case.suspect, null }) |only| {
        for (0..images) |_| {
            const seed = random.int(u64);
            try run.check_image(.{ .random = .{ .seed = seed, .only = only } });
        }
    }
}

/// Cuts the power at every change `body` makes after `setup` and checks what may be left.
/// Returns what the run saw, for claims of the test about its own script.
fn run_script(case: Case) !fx.Stats {
    assert(script_images >= 1);
    assert(case.body.len >= 1);
    var run: Run = undefined;
    try init_run(&run, case);
    defer run.deinit();

    const steps: fx.Script = .{ .setup = case.setup, .body = case.body };
    for (0..script_cuts_max) |cut| {
        const stop = try run.script(steps, null, @intCast(cut));
        defer run.script_end();
        if (stop == .finished) break;
        errdefer std.log.err("page size {d}, cut at {d}", .{ case.page_size, cut });
        try run.check_image(.everything);
        try run.check_image(.nothing);
        try check_images(&run, case, script_images);
    } else return error.TestUnexpectedResult; // The script never ended.
    try testing.expect(run.stats.images >= script_images);
    try testing.expect(run.stats.applied >= 1); // Some op in flight got through whole.
    return run.stats;
}

/// The same with the process killed at every change first, and started again before the cut,
/// which falls among the first changes of the new process: the recovery and the ops after it.
fn run_restart_script(case: Case) !void {
    assert(restart_images >= 1);
    assert(restart_cuts <= script_cuts_max);
    var run: Run = undefined;
    try init_run(&run, case);
    defer run.deinit();

    const steps: fx.Script = .{ .setup = case.setup, .body = case.body };
    for (0..script_cuts_max) |kill| {
        for (0..restart_cuts) |cut| {
            const stop = try run.script(steps, @intCast(kill), @intCast(cut));
            defer run.script_end();
            if (stop == .not_killed) {
                try testing.expect(kill >= 1);
                try testing.expect(run.stats.images >= 100);
                return;
            }
            if (stop == .finished) break;
            errdefer std.log.err("killed at {d}, cut at {d}", .{ kill, cut });
            try check_images(&run, case, restart_images);
        }
    } else return error.TestUnexpectedResult;
}

test "kv power: a put cut short on the disk leaves a log that opens" {
    // KOZ-65: the values stay in the log, so nothing but the log is written.
    for (sizes) |page_size| _ = try run_script(.{
        .page_size = page_size,
        .segment_bytes = null,
        .suspect = fx.log_path,
        .setup = &.{
            .{ .put = .{ .key = 1, .len = 60 } },
            .{ .put = .{ .key = 2, .len = 60 } },
        },
        .body = &.{
            .{ .put = .{ .key = 1, .len = 70 } },
            .{ .put = .{ .key = 2, .len = 80 } },
        },
    });
}

/// Ten long chains and then all but the last one freed: 170 free pages at 512 B, more than one
/// trunk page can name.
const chains_freed = chains: {
    var steps: [19]Step = undefined;
    for (0..10) |key| steps[key] = .{ .put = .{ .key = key, .len = 9000 } };
    for (0..9) |key| steps[10 + key] = .{ .delete = key };
    break :chains steps;
};

test "kv power: a free list cut short on the disk still hands out pages" {
    // KOZ-66: the list goes from one trunk page to two or back while the power is cut.
    for (sizes) |page_size| {
        const stats = try run_script(.{
            .page_size = page_size,
            .segment_bytes = null,
            .suspect = fx.pages_path,
            .setup = &chains_freed,
            .body = &.{
                .{ .delete = 9 },
                .{ .put = .{ .key = 0, .len = 8000 } },
                .checkpoint,
                .{ .put = .{ .key = 0, .len = 60 } },
                .{ .put = .{ .key = 1, .len = 1000 } },
            },
        });
        if (page_size == 512) try testing.expect(stats.trunks_max >= 2);
    }
}

test "kv power: a page file that grew only on paper opens" {
    // KOZ-68: every put needs new pages, and there are no free ones.
    for (sizes) |page_size| _ = try run_script(.{
        .page_size = page_size,
        .segment_bytes = null,
        .suspect = fx.pages_path,
        .setup = &.{.{ .put = .{ .key = 1, .len = 60 } }},
        .body = &.{
            .{ .put = .{ .key = 2, .len = 3000 } },
            .{ .put = .{ .key = 3, .len = 5000 } },
        },
    });
}

test "kv power: a checkpoint that deletes several segments leaves no hole in the log" {
    _ = try run_script(.{
        .page_size = 512,
        .segment_bytes = segment_bytes_short,
        .suspect = fx.log_path,
        .setup = &.{},
        .body = &.{
            .{ .put = .{ .key = 1, .len = 60 } },
            .{ .put = .{ .key = 2, .len = 60 } },
            .{ .put = .{ .key = 3, .len = 60 } },
            .{ .put = .{ .key = 4, .len = 60 } },
            .checkpoint,
            .{ .put = .{ .key = 1, .len = 70 } },
        },
    });
}

test "kv power: a process killed and started again before the cut loses nothing" {
    // What a killed process leaves is whole to every reader and partly unsynced: recovery must
    // make the log and its names durable before it builds on them.
    try run_restart_script(.{
        .page_size = 512,
        .segment_bytes = segment_bytes_short,
        .suspect = fx.log_path,
        .setup = &.{.{ .put = .{ .key = 1, .len = 60 } }},
        .body = &.{
            .{ .put = .{ .key = 1, .len = 70 } },
            .{ .put = .{ .key = 2, .len = 1500 } },
        },
    });
}

/// `rounds` rounds from one seed.
fn run_random(page_size: u32, seed: u64, rounds: u32, plan: fx.Round) !fx.Stats {
    assert(page_size >= 512);
    assert(rounds >= 1);
    errdefer std.log.err("page size {d}, seed {x}", .{ page_size, seed });
    var run: Run = undefined;
    try Run.init(&run, page_size, seed);
    defer run.deinit();

    for (0..rounds) |_| try run.round(plan);
    return run.stats;
}

test "kv power: random runs cut at random changes" {
    var total: fx.Stats = .{};
    for ([_]u32{ 512, 4096 }) |page_size| {
        for (0..seeds) |n| {
            const plan: fx.Round = .{ .ops = 60, .kills = 2, .early = false, .images = 4 };
            total.add(try run_random(page_size, seed_first + n, 4, plan));
        }
    }
    try testing.expect(total.committed >= 100); // Not vacuous.
    try testing.expect(total.checkpoints >= 1);
    try testing.expect(total.reopens >= 1);
    try testing.expect(total.kills >= 1);
    try testing.expect(total.cut_open >= 1);
    try testing.expect(total.cut_op >= 1);
}
