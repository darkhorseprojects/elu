const std = @import("std");

const std_names = [_][]const u8{
    "iter", "list", "map",  "bytes", "text", "json", "math", "crypto",
    "fs",   "net",  "http", "sys",   "task", "pkg",  "cli",  "dev",
};

fn lzCompress(alloc: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var lit_start: usize = 0;
    const flushLit = struct {
        fn f(a: std.mem.Allocator, dst: *std.ArrayList(u8), s: []const u8) !void {
            var p: usize = 0;
            while (p < s.len) {
                const n = @min(s.len - p, 128);
                try dst.append(a, @intCast(n - 1));
                try dst.appendSlice(a, s[p .. p + n]);
                p += n;
            }
        }
    }.f;
    while (i < src.len) {
        var best_len: usize = 0;
        var best_dist: usize = 0;
        const win = if (i > 2048) i - 2048 else 0;
        const max_l = @min(@as(usize, 18), src.len - i);
        if (max_l >= 3) {
            var j = i;
            while (j > win) {
                j -= 1;
                if (src[j] == src[i] and src[j + 1] == src[i + 1] and src[j + 2] == src[i + 2]) {
                    var l: usize = 3;
                    while (l < max_l and src[j + l] == src[i + l]) : (l += 1) {}
                    if (l > best_len) {
                        best_len = l;
                        best_dist = i - j;
                        if (l == max_l) break;
                    }
                }
            }
        }
        if (best_len >= 3) {
            if (i > lit_start) try flushLit(alloc, &out, src[lit_start..i]);
            const d = best_dist - 1;
            try out.append(alloc, 0x80 | @as(u8, @intCast((best_len - 3) << 3)) | @as(u8, @intCast(d >> 8)));
            try out.append(alloc, @truncate(d));
            i += best_len;
            lit_start = i;
        } else i += 1;
    }
    if (i > lit_start) try flushLit(alloc, &out, src[lit_start..i]);
    return out.toOwnedSlice(alloc);
}

fn addStdImports(b: *std.Build, mod: *std.Build.Module) void {
    const wf = b.addWriteFiles();
    inline for (std_names) |name| {
        const raw = @embedFile("std/" ++ name ++ ".elu");
        const packed_bytes = lzCompress(b.allocator, raw) catch @panic("oom");
        const f = wf.add("std_" ++ name ++ ".lz", packed_bytes);
        mod.addAnonymousImport("std_" ++ name, .{ .root_source_file = f });
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const small = optimize == .small;

    const elu_mod = b.addModule("elu", .{
        .root_source_file = b.path("src/elu.zig"),
        .target = target,
        .optimize = optimize,
        .strip = small,
        .unwind_tables = if (small) .none else null,
        .omit_frame_pointer = if (small) true else null,
    });

    const c_api_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .link_libc = true,
        .imports = &.{.{ .name = "elu", .module = elu_mod }},
        .target = target,
        .optimize = optimize,
        .strip = small,
        .unwind_tables = if (small) .none else null,
        .omit_frame_pointer = if (small) true else null,
    });
    const core_lib = b.addLibrary(.{ .name = "elu_core", .linkage = .static, .root_module = c_api_mod });
    core_lib.installHeader(b.path("include/elu.h"), "elu.h");
    b.installArtifact(core_lib);

    const host_mod = b.createModule(.{
        .root_source_file = b.path("src/host.zig"),
        .link_libc = true,
        .imports = &.{ .{ .name = "elu", .module = elu_mod }, .{ .name = "c_api", .module = c_api_mod } },
        .target = target,
        .optimize = optimize,
        .strip = small,
        .unwind_tables = if (small) .none else null,
        .omit_frame_pointer = if (small) true else null,
    });
    addStdImports(b, host_mod);

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .link_libc = true,
        .imports = &.{ .{ .name = "elu", .module = elu_mod }, .{ .name = "host", .module = host_mod } },
        .target = target,
        .optimize = optimize,
        .strip = small,
        .unwind_tables = if (small) .none else null,
        .omit_frame_pointer = if (small) true else null,
    });
    cli_mod.addAnonymousImport("elu_package", .{ .root_source_file = b.path("build.zig.zon") });

    const exe = b.addExecutable(.{ .name = "elu", .root_module = cli_mod });
    if (small) {
        exe.link_gc_sections = true;
        exe.link_function_sections = true;
        exe.link_data_sections = true;
    }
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
