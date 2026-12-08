const std = @import("std");

const std_names = [_][]const u8{
    "iter", "list", "map",  "bytes", "text", "math", "crypto",
    "fs",   "net",  "http", "sys",   "task", "pkg",  "cli",
    "dev",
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

    const core_lib = b.addLibrary(.{ .name = "elu_core", .linkage = .static, .root_module = elu_mod });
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
            .root_source_file = b.path("tests/all_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "elu", .module = elu_mod }, .{ .name = "host", .module = host_mod } },
        }),
    });
    b.step("test", "Run Elu test suite").dependOn(&b.addRunArtifact(tests).step);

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
}
