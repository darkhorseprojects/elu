const std = @import("std");
const testing = std.testing;
const elu = @import("elu");

fn fuzzCompile(alloc: std.mem.Allocator, seed: u64, iters: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const tokens = [_][]const u8{
        "[",     "]",     " ",      "\n",    "let ",  "lambda ",  "if ",    "cond ",                "case ", "vec ",  "node ", "put ",
        "cast ", "bits ", "spawn ", "step ", "view ", "restore ", "fail ",  "import ",              "+ ",    "/ ",    "= ",    "x",
        "y",     "f",     ":a",     ":b",    "0",     "1",        "-1",     "99999999999999999999", "1.5",   "true",  "nil",   "i64",
        "u8",    "f64",   "?i64",   "text",  "any",   "handle",   "\"hi\"", "\"\\x\"",              "`raw`", "``r``", "#c\n",
    };
    var buf: [256]u8 = undefined;
    var rt = try elu.Runtime.init(alloc);
    defer rt.deinit();

    for (0..iters) |i| {
        const len: usize = if ((i & 3) == 0) blk: {
            const n = rng.intRangeAtMost(usize, 0, 96);
            rng.bytes(buf[0..n]);
            break :blk n;
        } else blk: {
            var pos: usize = 0;
            const ntoks = rng.intRangeAtMost(usize, 1, 24);
            for (0..ntoks) |_| {
                const tok = tokens[rng.intRangeLessThan(usize, 0, tokens.len)];
                if (pos + tok.len > buf.len) break;
                @memcpy(buf[pos .. pos + tok.len], tok);
                pos += tok.len;
            }
            break :blk pos;
        };
        if (elu.compile_mod.compile(&rt, alloc, buf[0..len], .{ .grants = 0, .max_bytes = 256 * 1024 })) |f| {
            f.unit.deinit();
        } else |_| {}
        try testing.expectEqual(@as(usize, 0), rt.code_bytes.load(.monotonic));
    }
}

fn fuzzSandboxExec(alloc: std.mem.Allocator, seed: u64, iters: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const ops_int = [_][]const u8{ "+", "-", "*", "/", "%", "band", "bor", "bxor", "shl", "shr" };
    var src_buf: [512]u8 = undefined;
    var rt = try elu.Runtime.init(alloc);
    defer rt.deinit();

    for (0..iters) |_| {
        const op = ops_int[rng.intRangeLessThan(usize, 0, ops_int.len)];
        const a = rng.intRangeAtMost(i64, -50, 50);
        const b = rng.intRangeAtMost(i64, -5, 50);
        const n = rng.intRangeAtMost(u64, 0, 200);
        const kind = rng.intRangeLessThan(u8, 0, 4);
        const src = switch (kind) {
            0 => std.fmt.bufPrint(&src_buf, "[{s} {d} {d}]", .{ op, a, b }) catch unreachable,
            1 => std.fmt.bufPrint(&src_buf, "[let v [vec [cast {d} u64] {d} i64]] [v [cast {d} u64]]", .{ n, a, rng.intRangeAtMost(u64, 0, 220) }) catch unreachable,
            2 => std.fmt.bufPrint(&src_buf, "[let f [lambda [k i64] [if [<= k 0] 0 [f [- k 1]]] i64]] [f {d}]", .{rng.intRangeAtMost(i64, 0, 2000)}) catch unreachable,
            else => std.fmt.bufPrint(&src_buf, "[let c [spawn `[{s} {d} {d}]` nil [cast 200 u64] [cast 65536 u64]]] [step c [cast 200 u64]]", .{ op, a, b }) catch unreachable,
        };
        const budget = elu.Allowance{ .fuel = 500, .bytes = 128 * 1024 };
        const m = rt.spawn(src, .{ .compile = .{ .grants = 0 }, .allowance = budget }) catch continue;
        defer m.close();
        const st = m.advance(500, null) catch continue;
        try testing.expect(st == .done or st == .failed or st == .ready);
        try testing.expect(m.fuel_used <= budget.fuel);
        try testing.expect(m.memUsed() <= budget.bytes);
    }
}

fn fuzzGraphDecoder(alloc: std.mem.Allocator, seed: u64, iters: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var rt = try elu.Runtime.init(alloc);
    defer rt.deinit();

    const mv = try rt.spawn("[let x 7] [node :v [vec [cast 4 u64] true bool] :f [lambda [y i64] [+ x y] i64]]", .{ .allowance = .{ .fuel = 50_000, .bytes = 2 * 1024 * 1024 } });
    defer mv.close();
    const sv = try mv.advance(50_000, null);
    const val_snap = try elu.graph.view(alloc, mv, sv.done, .{});
    defer alloc.free(val_snap);

    const mm = try rt.spawn("[let loop [lambda [n i64] [if [= n 0] 1 [loop [- n 1]]] i64]] [loop 50]", .{ .compile = .{ .grants = 0 }, .allowance = .{ .fuel = 50_000, .bytes = 1024 * 1024 } });
    defer mm.close();
    _ = try mm.advance(5, null);
    const mach_snap = try elu.graph.viewMachine(alloc, mm, .{});
    defer alloc.free(mach_snap);

    var rt2 = try elu.Runtime.init(alloc);
    defer rt2.deinit();
    const dst = try elu.Machine.init(&rt2, .{ .fuel = 200_000, .bytes = 4 * 1024 * 1024 }, 0);
    defer dst.close();

    var scratch: [4096]u8 = undefined;
    for (0..iters) |i| {
        const is_mach = (i & 1) == 1;
        const base = if (is_mach) mach_snap else val_snap;
        const n = @min(base.len, scratch.len);
        @memcpy(scratch[0..n], base[0..n]);
        var len: usize = n;
        const muts = rng.intRangeAtMost(usize, 1, 6);
        for (0..muts) |_| {
            switch (rng.intRangeLessThan(u8, 0, 3)) {
                0 => if (len > 0) {
                    scratch[rng.intRangeLessThan(usize, 0, len)] ^= (@as(u8, 1) << rng.intRangeAtMost(u3, 0, 7));
                },
                1 => if (len > 0) {
                    scratch[rng.intRangeLessThan(usize, 0, len)] = rng.int(u8);
                },
                else => if (len > 1) {
                    len = rng.intRangeAtMost(usize, 0, len);
                },
            }
        }
        const types_before = rt2.types.count();
        const syms_before = rt2.symCount();
        dst.fuel = 200_000;
        if (is_mach) {
            if (elu.graph.restoreKind(dst, scratch[0..len], 1)) |v| {
                dst.reclaimHandle(v.bits);
            } else |_| {
                try testing.expectEqual(types_before, rt2.types.count());
                try testing.expectEqual(syms_before, rt2.symCount());
            }
        } else {
            if (elu.graph.restore(dst, scratch[0..len])) |v| {
                if (rt2.types.isRef(v.ty)) dst.activePool().release(&rt2.types, v.bits);
            } else |_| {
                try testing.expectEqual(types_before, rt2.types.count());
                try testing.expectEqual(syms_before, rt2.symCount());
            }
        }
    }
}

test "fuzz: compiler, sandbox execution, and ELUG decoder invariants" {
    try fuzzCompile(testing.allocator, 0xE10_C0DE, 400);
    try fuzzSandboxExec(testing.allocator, 0xE10_E8EC, 250);
    try fuzzGraphDecoder(testing.allocator, 0xE10_64A9, 500);
}

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa_state.deinit() == .ok);
    const alloc = gpa_state.allocator();
    try fuzzCompile(alloc, 0xE10_C0DE_01, 4000);
    try fuzzSandboxExec(alloc, 0xE10_E8EC_01, 2000);
    try fuzzGraphDecoder(alloc, 0xE10_64A9_01, 4000);
}
