//! Build graph for strata: library module, CLI, unit tests, tidy, bench and docs steps.
//!
//! Steps:
//!   zig build            - build library + CLI
//!   zig build test       - run all unit tests and the tidy checks
//!   zig build check      - compile the unit tests for any target, without running them
//!   zig build test-races - run the tests with many threads under the thread sanitizer (Linux)
//!   zig build bench      - run benchmarks (always built with `.fast`)
//!   zig build docs       - generate API docs into zig-out/docs
//!
//! Allocation: the build graph allocates only through the build runner's arena. No strata
//! code runs at build time.

const std = @import("std");

/// Declares every build step; see the module header for the list.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = addLibraryModule(b, target, null);
    const exe = addCliExecutable(b, mod, target, optimize);
    addRunStep(b, exe);

    const test_step = b.step("test", "Run unit tests");
    const mod_tests = addTestStep(b, mod, exe, test_step);
    addCheckStep(b, mod);
    addRacesStep(b, target);
    addTidyStep(b, test_step);
    addBenchStep(b, mod, target, test_step);
    addDocsStep(b, mod_tests);
}

/// Public library module — consumers `@import("strata")`; or a private one with the sanitizer.
fn addLibraryModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    sanitize_thread: ?bool,
) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    const settings: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = sanitize_thread,
        .sanitize_thread = sanitize_thread,
        .imports = &.{.{ .name = "build_options", .module = options.createModule() }},
    };
    if (sanitize_thread != null) return b.createModule(settings);
    return b.addModule("strata", settings);
}

/// CLI executable (diagnostics, version, small utilities).
fn addCliExecutable(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "strata",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "strata", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);
    return exe;
}

fn addRunStep(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const run_step = b.step("run", "Run the CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
}

fn addTestStep(
    b: *std.Build,
    mod: *std.Build.Module,
    exe: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
) *std.Build.Step.Compile {
    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    return mod_tests;
}

/// Compiles the whole library, which the CLI uses only a small part of. CI runs it for each
/// target that it has no machine for.
fn addCheckStep(b: *std.Build, mod: *std.Build.Module) void {
    const tests = b.addTest(.{ .name = "check", .root_module = mod });
    const check_step = b.step("check", "Compile the unit tests without running them");
    check_step.dependOn(&tests.step);
}

/// The tests with many threads under the thread sanitizer, which reports two that use the same
/// memory without an order between them, whether anything went wrong this time or not.
fn addRacesStep(b: *std.Build, target: std.Build.ResolvedTarget) void {
    const tests = b.addTest(.{
        .name = "races",
        .root_module = addLibraryModule(b, target, true),
        .filters = &.{"threads:"},
    });
    const races_step = b.step("test-races", "Run the tests with threads under the sanitizer");
    races_step.dependOn(&b.addRunArtifact(tests).step);
}

/// Tidy lint (Tiger Style mechanical checks) — always runs as part of `test`, together with
/// tidy's own unit tests (`tools/tidy.zig` imports every module under `tools/tidy/`).
fn addTidyStep(b: *std.Build, test_step: *std.Build.Step) void {
    const tidy_module = b.createModule(.{
        .root_source_file = b.path("tools/tidy.zig"),
        .target = b.graph.host,
    });
    const tidy_tests = b.addTest(.{ .root_module = tidy_module });
    test_step.dependOn(&b.addRunArtifact(tidy_tests).step);

    const tidy = b.addExecutable(.{
        .name = "tidy",
        .root_module = tidy_module,
    });
    const run_tidy = b.addRunArtifact(tidy);
    // Absolute, because tidy resolves `--baseline` against `--root`, not against its own cwd.
    run_tidy.addArg("--root");
    run_tidy.addDirectoryArg2(b.path("."), .{ .make_absolute = true });
    run_tidy.addArg("--baseline");
    run_tidy.addFileArg2(b.path("tools/tidy_baseline.txt"), .{ .make_absolute = true });
    test_step.dependOn(&run_tidy.step);

    const tidy_step = b.step("tidy", "Run the tidy lint on its own");
    tidy_step.dependOn(&run_tidy.step);
}

/// The `.fast` bench executable is compiled (not run) by `zig build test`, so `main` cannot
/// drift from std; the harness is also built as a debug test binary, which checks its kernels
/// and report formatting without timing anything.
fn addBenchStep(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    test_step: *std.Build.Step,
) void {
    const bench = b.addExecutable(.{
        .name = "strata-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/main.zig"),
            .target = target,
            .optimize = .fast,
            .imports = &.{
                .{ .name = "strata", .module = mod },
            },
        }),
    });
    const bench_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/main.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "strata", .module = mod },
            },
        }),
    });
    test_step.dependOn(&b.addRunArtifact(bench_tests).step);
    test_step.dependOn(&bench.step);
    const run_bench = b.addRunArtifact(bench);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run benchmarks");
    bench_step.dependOn(&run_bench.step);
}

fn addDocsStep(b: *std.Build, mod_tests: *std.Build.Step.Compile) void {
    const docs = b.addInstallDirectory(.{
        .source_dir = mod_tests.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate API documentation");
    docs_step.dependOn(&docs.step);
}
