const std = @import("std");
const elu = @import("elu");
const host = @import("host");
const ty = elu.ty;

fn median(vals: []u64) u64 {
    std.mem.sort(u64, vals, {}, std.sort.asc(u64));
    return vals[vals.len / 2];
}

const BenchFn = struct {
    m: *elu.Machine,
    f: *elu.Fn,
    fn deinit(self: BenchFn) void {
        self.m.close();
    }
};

fn compileLambdaFn(rt: *elu.Runtime, src: []const u8) !BenchFn {
    const m = try rt.spawn(src, .{ .allowance = .{ .fuel = 100_000, .bytes = 256 * 1024 } });
    errdefer m.close();
    const res = try m.advance(100_000, null);
    const lf: *elu.Fn = @ptrFromInt(elu.Pool.slots(res.done.bits)[0]);
    return .{ .m = m, .f = lf };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var out_buf: [4096]u8 = undefined;
    var out_w: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};

    var rt = try elu.Runtime.init(gpa);
    defer rt.deinit();

    const sum_src = "[let sum [lambda [i i64 n i64 acc i64] [if [< i n] [sum [+ i 1] n [+ acc i]] acc] i64]] sum";
    var comp_times: [7]u64 = undefined;
    for (0..7) |r| {
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        const cf = try elu.compile_mod.compile(&rt, gpa, sum_src, .{});
        const t1 = std.Io.Clock.awake.now(io).nanoseconds;
        cf.unit.deinit();
        comp_times[r] = @intCast(t1 - t0);
    }
    const sum_fn = try compileLambdaFn(&rt, sum_src);
    defer sum_fn.deinit();
    try out.print("compile-to-native (median 7): {d:.2} us\n", .{@as(f64, @floatFromInt(median(&comp_times))) / 1e3});

    var std_times: [7]u64 = undefined;
    for (0..7) |r| {
        var r2 = try elu.Runtime.init(gpa);
        defer r2.deinit();
        var hc: host.HostCtx = .{ .io = io, .gpa = gpa };
        try host.registerAll(&r2, &hc);
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        for (host.std_modules) |mod| {
            const msrc = try host.stdSrc(gpa, mod.src);
            defer gpa.free(msrc);
            const mf = try elu.compile_mod.compile(&r2, gpa, msrc, .{});
            mf.unit.deinit();
        }
        const t1 = std.Io.Clock.awake.now(io).nanoseconds;
        std_times[r] = @intCast(t1 - t0);
    }
    try out.print("std init ({d} modules, median 7): {d:.2} us\n", .{ host.std_modules.len, @as(f64, @floatFromInt(median(&std_times))) / 1e3 });

    var int_times: [7]u64 = undefined;
    const N: u64 = 30_000_000;
    for (0..7) |r| {
        const m = try elu.Machine.init(&rt, .{ .fuel = 1_000_000_000 }, 0);
        defer m.close();
        try m.resetAndPush(sum_fn.f, 0, &.{ .{ .ty = ty.I64, .bits = 0 }, .{ .ty = ty.I64, .bits = N }, .{ .ty = ty.I64, .bits = 0 } });
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        const res = try m.advance(1_000_000_000, null);
        const t1 = std.Io.Clock.awake.now(io).nanoseconds;
        if (res.done.bits != N * (N - 1) / 2) return error.BadResult;
        int_times[r] = @intCast(t1 - t0);
    }
    try out.print("30M int loop (native, median 7): {d:.2} ms\n", .{@as(f64, @floatFromInt(median(&int_times))) / 1e6});

    const flt_fn = try compileLambdaFn(&rt, "[let fsum [lambda [i i64 n i64 acc f64] [if [< i n] [fsum [+ i 1] n [+ acc 0.5]] acc] f64]] fsum");
    defer flt_fn.deinit();
    var flt_times: [7]u64 = undefined;
    for (0..7) |r| {
        const m = try elu.Machine.init(&rt, .{ .fuel = 1_000_000_000 }, 0);
        defer m.close();
        try m.resetAndPush(flt_fn.f, 0, &.{ .{ .ty = ty.I64, .bits = 0 }, .{ .ty = ty.I64, .bits = N }, .{ .ty = ty.F64, .bits = @bitCast(@as(f64, 0.0)) } });
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        const res = try m.advance(1_000_000_000, null);
        const t1 = std.Io.Clock.awake.now(io).nanoseconds;
        if (@as(f64, @bitCast(res.done.bits)) != 15_000_000.0) return error.BadResult;
        flt_times[r] = @intCast(t1 - t0);
    }
    try out.print("30M float loop (native, median 7): {d:.2} ms\n", .{@as(f64, @floatFromInt(median(&flt_times))) / 1e6});

    const br_fn = try compileLambdaFn(&rt, "[let br [lambda [i i64 n i64 acc i64] [if [< i n] [if [= [band i 1] 0] [br [+ i 1] n [+ acc i]] [br [+ i 1] n [- acc i]]] acc] i64]] br");
    defer br_fn.deinit();
    var br_times: [7]u64 = undefined;
    const NB: u64 = 10_000_000;
    for (0..7) |r| {
        const m = try elu.Machine.init(&rt, .{ .fuel = 1_000_000_000 }, 0);
        defer m.close();
        try m.resetAndPush(br_fn.f, 0, &.{ .{ .ty = ty.I64, .bits = 0 }, .{ .ty = ty.I64, .bits = NB }, .{ .ty = ty.I64, .bits = 0 } });
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        const res = try m.advance(1_000_000_000, null);
        const t1 = std.Io.Clock.awake.now(io).nanoseconds;
        if (@as(i64, @bitCast(res.done.bits)) != -5_000_000) return error.BadResult;
        br_times[r] = @intCast(t1 - t0);
    }
    try out.print("10M branches (native, median 7): {d:.2} ms\n", .{@as(f64, @floatFromInt(median(&br_times))) / 1e6});

    const vec_n: usize = 1_000_000;
    const vadd_fn = try compileLambdaFn(&rt, "[let vadd [lambda [d [vec f64] a [vec f64] b [vec f64] k i64] [cond [[< k 10] [+ d a b] [vadd d a b [+ k 1]]] [else d]] [vec f64]]] vadd");
    defer vadd_fn.deinit();
    const node_ty = try rt.types.internNode(ty.F64);
    const vm = try elu.Machine.init(&rt, .{ .fuel = 1_000_000_000, .bytes = 64 * 1024 * 1024 }, 0);
    defer vm.close();
    const ha = try vm.allocObj(node_ty, vec_n, vec_n * 8);
    defer vm.activePool().release(&rt.types, @intFromPtr(ha));
    const hb = try vm.allocObj(node_ty, vec_n, vec_n * 8);
    defer vm.activePool().release(&rt.types, @intFromPtr(hb));
    const hd = try vm.allocObj(node_ty, vec_n, vec_n * 8);
    defer vm.activePool().release(&rt.types, @intFromPtr(hd));
    const pa: [*]f64 = @ptrCast(@alignCast(elu.Pool.payload(ha)));
    const pb: [*]f64 = @ptrCast(@alignCast(elu.Pool.payload(hb)));
    const pd: [*]f64 = @ptrCast(@alignCast(elu.Pool.payload(hd)));
    for (0..vec_n) |i| {
        pa[i] = @floatFromInt(i);
        pb[i] = 1.5;
    }

    var elu_simd: [7]u64 = undefined;
    var zig_simd: [7]u64 = undefined;
    for (0..7) |r| {
        try vm.resetAndPush(vadd_fn.f, 0, &.{ .{ .ty = node_ty, .bits = @intFromPtr(hd) }, .{ .ty = node_ty, .bits = @intFromPtr(ha) }, .{ .ty = node_ty, .bits = @intFromPtr(hb) }, .{ .ty = ty.I64, .bits = 0 } });
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        _ = try vm.advance(1_000_000_000, null);
        const t1 = std.Io.Clock.awake.now(io).nanoseconds;
        elu_simd[r] = @intCast(t1 - t0);

        const t2 = std.Io.Clock.awake.now(io).nanoseconds;
        for (0..10) |_| {
            const W = comptime std.simd.suggestVectorLength(f64) orelse 4;
            var i: usize = 0;
            while (i + W <= vec_n) : (i += W) {
                const va: @Vector(W, f64) = pa[i..][0..W].*;
                const vb: @Vector(W, f64) = pb[i..][0..W].*;
                pd[i..][0..W].* = va + vb;
            }
        }
        const t3 = std.Io.Clock.awake.now(io).nanoseconds;
        zig_simd[r] = @intCast(t3 - t2);
    }
    const ratio = @as(f64, @floatFromInt(median(&zig_simd))) / @as(f64, @floatFromInt(median(&elu_simd))) * 100.0;
    try out.print("SIMD 10M f64: Elu={d:.2} ms, Zig={d:.2} ms ({d:.1}% of Zig)\n", .{
        @as(f64, @floatFromInt(median(&elu_simd))) / 1e6,
        @as(f64, @floatFromInt(median(&zig_simd))) / 1e6,
        ratio,
    });

    const fib_src = "[let fib [lambda [n i64] [if [< n 2] n [+ [fib [- n 1]] [fib [- n 2]]]] i64]] [fib 28]";
    var seq_t: [5]u64 = undefined;
    var par_t: [5]u64 = undefined;
    for (0..5) |r| {
        rt.max_workers = 0;
        const ms = try rt.spawn(fib_src, .{ .allowance = .{ .fuel = 500_000_000, .bytes = 16 * 1024 * 1024 } });
        defer ms.close();
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        const rs = try ms.advance(500_000_000, null);
        const t1 = std.Io.Clock.awake.now(io).nanoseconds;
        if (rs.done.bits != 317811) return error.BadResult;
        seq_t[r] = @intCast(t1 - t0);

        rt.max_workers = 8;
        const mp = try rt.spawn(fib_src, .{ .allowance = .{ .fuel = 500_000_000, .bytes = 16 * 1024 * 1024 } });
        defer mp.close();
        const t2 = std.Io.Clock.awake.now(io).nanoseconds;
        const rp = try mp.advance(500_000_000, null);
        const t3 = std.Io.Clock.awake.now(io).nanoseconds;
        if (rp.done.bits != 317811) return error.BadResult;
        par_t[r] = @intCast(t3 - t2);
    }
    const ms_seq = @as(f64, @floatFromInt(median(&seq_t))) / 1e6;
    const ms_par = @as(f64, @floatFromInt(median(&par_t))) / 1e6;
    try out.print("fib(28) auto-par: seq={d:.2} ms, par={d:.2} ms ({d:.2}x)\n", .{ ms_seq, ms_par, ms_seq / ms_par });
}
