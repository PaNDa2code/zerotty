const std = @import("std");
const Build = std.Build;

const app_mod = @import("app.zig");
const profile_mod = @import("profile.zig");

/// Add a `zig build bench` step that runs the headless terminal-engine
/// benchmark. It reuses the fully wired `zerotty` module from the app artifact,
/// so no PTY/window/GPU is involved at runtime.
pub fn addBenchStep(b: *Build, cfg: profile_mod.ResolvedConfig) !*Build.Step {
    const app_artifact = try app_mod.buildAppArtifact(b, cfg);

    const zbench_dep = b.dependency("zbench", .{
        .target = cfg.target,
        .optimize = cfg.optimize,
    });
    const zbench = zbench_dep.module("zbench");

    const bench_exe = b.addExecutable(.{
        .name = "zerotty-engine-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmark/engine_bench.zig"),
            .target = cfg.target,
            .optimize = cfg.optimize,
            .imports = &.{
                .{ .name = "zerotty", .module = app_artifact.mod },
                .{ .name = "zbench", .module = zbench },
            },
        }),
        .use_llvm = cfg.use_llvm,
    });

    const run = b.addRunArtifact(bench_exe);
    const step = b.step("bench", "run headless terminal engine benchmark");
    step.dependOn(&run.step);
    return step;
}
