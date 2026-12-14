const std = @import("std");
const Build = std.Build;

const deps_mod = @import("deps.zig");
const shaders_mod = @import("shaders.zig");
const profiles_mod = @import("profile.zig");
const android_mod = @import("android.zig");
const assets_mod = @import("assets.zig");

pub fn runEsctest2(b: *Build, exe: *Build.Step.Compile) *Build.Step {
    const esctest2 = b.dependency("esctest2", .{});

    const run = b.addRunArtifact(exe);
    run.cwd = esctest2.path("esctest");

    run.addArgs(&.{
        "--command",
        \\python3 esctest.py; read -k 1 "?Press any key to close..."
    });

    const step = b.step("esctest2", "run esctest2 terminal tests");
    step.dependOn(&run.step);

    return step;
}

pub fn testAllRunStep(
    b: *Build,
    filters: []const []const u8,
    cfg: profiles_mod.ResolvedConfig,
) *Build.Step {
    const tests_root = b.path("src/root.zig");

    const tests_mod = b.createModule(.{
        .root_source_file = tests_root,
    });

    deps_mod.wireAllDeps(b, tests_mod, cfg) catch |err| {
        switch (err) {
            error.LazyDependencyNeeded => {},
        }
    };

    const unit_tests = b.addTest(.{
        .name = "zerotty tests",
        .root_module = tests_mod,
        .filters = filters,
    });

    const run_tests = b.addRunArtifact(unit_tests);

    return &run_tests.step;
}
