const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const core = b.createModule(.{
        .root_source_file = b.path("src/core/task.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_]*std.Build.Module{ root, core }) |m| {
        m.addAnonymousImport("sys", .{ .root_source_file = b.path("src/host/sys.zig") });
        m.addAnonymousImport("host", .{ .root_source_file = b.path("src/host/host.zig") });
    }
    for ([_][]const u8{ "std/bytes.elu", "std/crypto.elu", "std/json.elu", "std/math.elu", "std/test.elu", "std/text.elu", "tools/fmt.elu" }) |file| {
        root.addAnonymousImport(file, .{ .root_source_file = b.path(file) });
    }
    const exe = b.addExecutable(.{ .name = "elu", .root_module = root });
    b.installArtifact(exe);
    const lib = b.addLibrary(.{ .name = "elu_core", .linkage = .static, .root_module = core });
    lib.bundle_compiler_rt = true;
    lib.installHeader(b.path("include/elu.h"), "elu.h");
    b.installArtifact(lib);
    const tests = b.step("test", "Run Elu tests");
    for ([_][]const u8{ "safety_traps", "yield_spawn", "determinism", "syntax", "types", "language", "control", "collections", "cow", "closures", "modules", "tools", "stdlib" }) |suite| {
        const run = b.addRunArtifact(exe);
        run.addArg("test");
        run.addFileArg(b.path(b.fmt("tests/{s}.elu", .{suite})));
        tests.dependOn(&run.step);
    }
    for ([_][]const u8{ "c_abi", "native" }) |name| {
        const m = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        m.addIncludePath(b.path("include"));
        m.addCSourceFile(.{ .file = b.path(b.fmt("tests/{s}.c", .{name})), .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror", "-pedantic" } });
        m.linkLibrary(lib);
        tests.dependOn(&b.addRunArtifact(b.addExecutable(.{ .name = name, .root_module = m })).step);
    }
    for ([_][]const u8{ "runtime", "leaf" }) |name| {
        const mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        mod.addImport("elu", root);
        tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    }
}
