const std = @import("std");

const std_names = [_][]const u8{
    "iter", "list", "map",  "bytes", "text", "json", "math", "crypto",
    "fs",   "net",  "http", "sys",   "task", "pkg",  "cli",  "dev",
};

fn addStdImports(b: *std.Build, mod: *std.Build.Module) void {
    inline for (std_names) |name| {
        mod.addAnonymousImport("std_" ++ name, .{ .root_source_file = b.path("std/" ++ name ++ ".elu") });
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const elu_mod = b.addModule("elu", .{
        .root_source_file = b.path("src/elu.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize == .small,
        .unwind_tables = if (optimize == .small) .none else null,
        .single_threaded = optimize == .small,
    });

    const c_api_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .imports = &.{.{ .name = "elu", .module = elu_mod }},
        .target = target,
        .optimize = optimize,
        .strip = optimize == .small,
        .unwind_tables = if (optimize == .small) .none else null,
    });
    const core_lib = b.addLibrary(.{ .name = "elu_core", .linkage = .static, .root_module = c_api_mod });
    core_lib.installHeader(b.path("include/elu.h"), "elu.h");
    b.installArtifact(core_lib);

    const host_mod = b.createModule(.{
        .root_source_file = b.path("src/host.zig"),
        .imports = &.{.{ .name = "elu", .module = elu_mod }},
        .target = target,
        .optimize = optimize,
        .strip = optimize == .small,
        .unwind_tables = if (optimize == .small) .none else null,
        .single_threaded = optimize == .small,
    });
    host_mod.addAnonymousImport("elu_package", .{ .root_source_file = b.path("build.zig.zon") });
    addStdImports(b, host_mod);

    const exe = b.addExecutable(.{ .name = "elu", .root_module = host_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run Elu CLI").dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "elu", .module = elu_mod }, .{ .name = "host", .module = host_mod } },
        }),
    });
    const c_test = b.addExecutable(.{
        .name = "c_api_test",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    c_test.root_module.addCSourceFile(.{ .file = b.path("tests/c_api_test.c"), .flags = &.{ "-std=c99", "-Wall", "-Wextra" } });
    c_test.root_module.addIncludePath(b.path("include"));
    c_test.root_module.linkLibrary(core_lib);

    const test_step = b.step("test", "Run Elu test suite");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(c_test).step);

    const bench = b.addExecutable(.{
        .name = "elu_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = .fast,
            .imports = &.{ .{ .name = "elu", .module = elu_mod }, .{ .name = "host", .module = host_mod } },
        }),
    });
    b.step("bench", "Run Elu benchmarks").dependOn(&b.addRunArtifact(bench).step);

    const fuzz = b.addExecutable(.{
        .name = "elu_fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz_sandbox.zig"),
            .target = target,
            .optimize = .safe,
            .imports = &.{.{ .name = "elu", .module = elu_mod }},
        }),
    });
    b.step("fuzz", "Run 10,000-iteration sandbox fuzz campaign").dependOn(&b.addRunArtifact(fuzz).step);
}
