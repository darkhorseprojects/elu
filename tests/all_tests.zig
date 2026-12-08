const std = @import("std");
const elu = @import("elu");
const host = @import("host");
const ty = elu.ty;

fn runExpr(rt: *elu.Runtime, src: []const u8) !struct { val: elu.Value, fuel: u64 } {
    const f = try rt.compile(src, null, &.{});
    const m = try rt.create(f, &.{}, .{ .fuel = 50_000_000, .bytes = 16 * 1024 * 1024 });
    defer m.close();
    const res = try m.advance(50_000_000, null);
    return switch (res) {
        .done => |v| .{ .val = v, .fuel = m.fuel_used },
        .failed => error.EluFailed,
        else => error.UnexpectedYield,
    };
}

fn compileLambdaFn(rt: *elu.Runtime, src: []const u8) !*elu.Fn {
    const f = try rt.compile(src, null, &.{});
    const m = try rt.create(f, &.{}, .{ .fuel = 100_000, .bytes = 256 * 1024 });
    defer m.close();
    const res = try m.advance(100_000, null);
    return @ptrFromInt(elu.heap.Arena.slots(res.done.bits)[0]);
}

test "Slice A: scalars, arbitrary widths, interned atom symbols, bit-packed vecs, flat let, native tail loops & yield determinism" {
    const gpa = std.testing.allocator;
    var rt = try elu.Runtime.init(gpa);
    defer rt.deinit();

    try std.testing.expectEqual(@as(u64, 1764), (try runExpr(&rt, "[[lambda [x i64] [* x x] i64] 42]")).val.bits);
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[let x 20] [let y 22] [+ x y]")).val.bits);
    try std.testing.expectEqual(@as(u64, 255), (try runExpr(&rt, "[cast [cast 255 u8] u64]")).val.bits);
    try std.testing.expectEqual(@as(u64, 16), (try runExpr(&rt, "[shl [cast 1 u32] [cast 4 u32]]")).val.bits);
    try std.testing.expectEqual(@as(u64, 3), (try runExpr(&rt, "[band [bor 1 2] 7]")).val.bits);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -6))), (try runExpr(&rt, "[bxor 5 -1]")).val.bits);

    try std.testing.expect(!rt.types.isRef(ty.SYMBOL));
    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[= :ok :ok]")).val.bits);
    try std.testing.expectEqual(@as(u64, 0), (try runExpr(&rt, "[= :ok :err]")).val.bits);
    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[= [cast :hello text] \"hello\"]")).val.bits);
    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[= [cast \"hello\" symbol] :hello]")).val.bits);

    // Shadowing primitive type names works cleanly because [type ...] is separate from [let ...]
    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[let text \"hi\"] [let s text] [= s \"hi\"]")).val.bits);
    // 1-field positional node type is representable because [vec T] is separate from [node T]
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[type Box [node i64]] [let f [lambda [b Box] [get b 0] i64]] [f [node 42]]")).val.bits);

    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[cast [+ [cast 5 u3] [cast 4 u3]] u64]")).val.bits);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -2048))), (try runExpr(&rt, "[cast [+ [cast 2047 i12] [cast 1 i12]] i64]")).val.bits);
    try std.testing.expectEqual(@as(u64, 16777215), (try runExpr(&rt, "[cast [cast 16777215 u24] u64]")).val.bits);
    try std.testing.expectError(error.EluFailed, runExpr(&rt, "[cast 8 u3]"));

    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[let b [vec 100 0 u1]] [set b 73 [cast 1 u1]] [cast [get b 73] u64]")).val.bits);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -1000))), (try runExpr(&rt, "[let a [vec 8 0 i12]] [set a 5 [cast -1000 i12]] [cast [get a 5] i64]")).val.bits);
    try std.testing.expectError(error.EluFailed, runExpr(&rt, "[/ 10 0]"));
    try std.testing.expectError(error.EluFailed, runExpr(&rt, "[shl 1 64]"));

    // Native self-tail loop sum(0..1000): single-shot vs multi-quantum yield/resume produces identical result & fuel
    const fn_code = try compileLambdaFn(&rt, "[let sum [lambda [i i64 n i64 acc i64] [if [< i n] [sum [+ i 1] n [+ acc i]] acc] i64]] sum");
    const m1 = try rt.create(fn_code, &.{ .{ .ty = ty.I64, .bits = 0 }, .{ .ty = ty.I64, .bits = 1000 }, .{ .ty = ty.I64, .bits = 0 } }, .{});
    defer m1.close();
    const r1 = try m1.advance(10_000_000, null);
    try std.testing.expectEqual(@as(u64, 499500), r1.done.bits);

    const m2 = try rt.create(fn_code, &.{ .{ .ty = ty.I64, .bits = 0 }, .{ .ty = ty.I64, .bits = 1000 }, .{ .ty = ty.I64, .bits = 0 } }, .{});
    defer m2.close();
    var yields: usize = 0;
    var r2: elu.Value = .{ .ty = ty.UNIT };
    while (true) switch (try m2.advance(50, null)) {
        .ready => yields += 1,
        .done => |v| {
            r2 = v;
            break;
        },
        else => return error.Unexpected,
    };
    try std.testing.expect(yields > 10);
    try std.testing.expectEqual(r1.done.bits, r2.bits);
    try std.testing.expectEqual(m1.fuel_used, m2.fuel_used);
}

test "Slice B: vecs, nodes, inline field get/set, 3-arg SIMD, captures, GC, typed view/restore" {
    const gpa = std.testing.allocator;
    var rt = try elu.Runtime.init(gpa);
    defer rt.deinit();

    const vec_src =
        \\[let a [vec 100 1.5 f64]]
        \\[let b [vec 100 2.5 f64]]
        \\[let d [vec 100 0.0 f64]]
        \\[let v [+ d a b]]
        \\[let sum [lambda [i u64 acc f64]
        \\  [if [< i [len v]] [sum [+ i 1] [+ acc [get v i]]] acc]
        \\  f64]]
        \\[sum 0 0.0]
    ;
    try std.testing.expectApproxEqAbs(@as(f64, 400.0), @as(f64, @bitCast((try runExpr(&rt, vec_src)).val.bits)), 1e-9);

    try std.testing.expectEqual(@as(u64, 7), (try runExpr(&rt, "[let a [vec 4 7 i64]] [copy a 1 a 0 3] [get a 2]")).val.bits);
    // Inline native fixed-field get/set + mutator returns target node
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[let r [node :x 10 :y 12]] [let r2 [set r :x 30]] [+ [get r2 :x] [get r2 :y]]")).val.bits);
    try std.testing.expectEqual(@as(u64, 777), (try runExpr(&rt, "[let boxed [cast 777 any]] [cast boxed i64]")).val.bits);
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[let k 32] [let f [lambda [x i64] [+ x k] i64]] [f 10]")).val.bits);

    // Typed [restore bytes T] without explicit [cast ...]
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[type Pair [node :x i64 :y i64]] [let snap [view [node :x 40 :y 2]]] [let r [restore snap Pair]] [+ [get r :x] [get r :y]]")).val.bits);
    try std.testing.expectError(error.EluFailed, runExpr(&rt, "[restore [cast \"BAD!\" [vec u8]]]"));
    try std.testing.expectError(error.TypeMismatch, rt.compile("[spawn 123 nil 1000 65536]", null, &.{}));

    // fail preserves :reason and types as never inside if
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[if false [fail :never-hit] 42]")).val.bits);
    // when, cond, and case (symbol, int, bool exhaustive, text, duplicate rejection)
    try std.testing.expectEqual(@as(u64, 2), (try runExpr(&rt, "[cond [false 1] [true 2] [else 3]]")).val.bits);
    try std.testing.expectEqual(@as(u64, 3), (try runExpr(&rt, "[cond [false 1] [false 2] [else 3]]")).val.bits);
    try std.testing.expectEqual(@as(u64, 99), (try runExpr(&rt, "[let a [vec 1 0 i64]] [when true [set a 0 99]] [get a 0]")).val.bits);
    try std.testing.expectEqual(@as(u64, 0), (try runExpr(&rt, "[let a [vec 1 0 i64]] [when false [set a 0 99]] [get a 0]")).val.bits);
    try std.testing.expectError(error.TypeMismatch, rt.compile("[+ [when true 42] 1]", null, &.{}));
    try std.testing.expectEqual(@as(u64, 20), (try runExpr(&rt, "[case :b [:a 10] [:b 20] [else 30]]")).val.bits);
    try std.testing.expectEqual(@as(u64, 30), (try runExpr(&rt, "[case :z [:a 10] [:b 20] [else 30]]")).val.bits);
    try std.testing.expectEqual(@as(u64, 200), (try runExpr(&rt, "[case 2 [1 100] [2 200] [else 300]]")).val.bits);
    try std.testing.expectEqual(@as(u64, 7), (try runExpr(&rt, "[case true [false 5] [true 7]]")).val.bits);
    try std.testing.expectEqual(@as(u64, 2), (try runExpr(&rt, "[case \"hi\" [\"no\" 1] [\"hi\" 2] [else 3]]")).val.bits);
    try std.testing.expectError(error.InvalidForm, rt.compile("[case :a [:a 1] [:a 2] [else 3]]", null, &.{}));
    {
        const ff = try rt.compile("[if true [fail :custom-boom] 42]", null, &.{});
        const fm = try rt.create(ff, &.{}, .{});
        defer fm.close();
        const fres = try fm.advance(10_000, null);
        try std.testing.expect(fres == .failed);
        try std.testing.expectEqualStrings("custom-boom", fres.failed.reason);
    }

    const gc_fn = try compileLambdaFn(&rt, "[let alloc-loop [lambda [i i64 n i64 acc i64] [cond [[< i n] [let a [vec 64 i i64]] [alloc-loop [+ i 1] n [+ acc [cast [len a] i64]]]] [else acc]] i64]] alloc-loop");
    const mg = try rt.create(gc_fn, &.{ .{ .ty = ty.I64, .bits = 0 }, .{ .ty = ty.I64, .bits = 2000 }, .{ .ty = ty.I64, .bits = 0 } }, .{ .fuel = 50_000_000, .bytes = 256 * 1024 });
    defer mg.close();
    const rgc = try mg.advance(50_000_000, null);
    try std.testing.expectEqual(@as(u64, 2000 * 64), rgc.done.bits);
    try std.testing.expect(mg.arena.gc_count > 0);
}

fn asyncHostDummy(_: *anyopaque, _: *elu.Machine, _: []const elu.Value) anyerror!elu.Value {
    return .{ .ty = ty.I64, .bits = 0 };
}

test "Slice C: backtick raw compile with env attenuation, async ticket, child isolation, portable cross-runtime graph" {
    const gpa = std.testing.allocator;
    var rt = try elu.Runtime.init(gpa);
    defer rt.deinit();

    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[let h [spawn `[+ 40 2]` nil 10000 65536]] [cast [get [step h 10000] :val] i64]")).val.bits);
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[let h [spawn `[let y 2] [+ x y]` [node :x 40] 10000 65536]] [cast [get [step h 10000] :val] i64]")).val.bits);

    const sum_fn = try compileLambdaFn(&rt, "[let sum [lambda [i i64 n i64 acc i64] [if [< i n] [sum [+ i 1] n [+ acc i]] acc] i64]] sum");
    const m = try rt.create(sum_fn, &.{ .{ .ty = ty.I64, .bits = 0 }, .{ .ty = ty.I64, .bits = 50 }, .{ .ty = ty.I64, .bits = 0 } }, .{ .fuel = 1_000_000, .bytes = 2 * 1024 * 1024 });
    defer m.close();
    const cid = try m.spawnChild(sum_fn, &.{ .{ .ty = ty.I64, .bits = 0 }, .{ .ty = ty.I64, .bits = 10 }, .{ .ty = ty.I64, .bits = 0 } }, .{ .fuel = 100_000, .bytes = 256 * 1024 }, 0);
    try std.testing.expectEqual(@as(u64, 45), (try m.getChild(cid).?.advance(100_000, null)).done.bits);

    const f_sig = try rt.types.intern(.fn_type, &.{.{ .ty = ty.I64 }}, ty.I64);
    var dummy: u8 = 0;
    _ = try rt.registerAuthority("fetch", f_sig, asyncHostDummy, @ptrCast(&dummy), true);
    try std.testing.expectError(error.EluFailed, runExpr(&rt, "[spawn `[[import :host :fetch] 10]` nil 10000 65536]"));
    const hc = try rt.compile("[+ [[import :host :fetch] 10] 5]", null, &.{});
    const hm = try rt.create(hc, &.{}, .{});
    defer hm.close();
    const req = try hm.advance(1000, null);
    try std.testing.expect(req == .pending);
    const done = try hm.advance(1000, .{ .ticket = req.pending.ticket, .value = .{ .ty = ty.I64, .bits = 37 } });
    try std.testing.expectEqual(@as(u64, 42), done.done.bits);

    // Cross-runtime portable graph (different TypeId & SymbolId numbering in rt2!)
    var encoded: []u8 = undefined;
    {
        var rt1 = try elu.Runtime.init(gpa);
        defer rt1.deinit();
        const sc = try rt1.compile("[node :tag :checkpoint :msg \"hello-elu\" :n 42]", null, &.{});
        const sm = try rt1.create(sc, &.{}, .{});
        defer sm.close();
        encoded = try elu.graph.view(gpa, sm, (try sm.advance(10_000, null)).done);
    }
    defer gpa.free(encoded);
    {
        var rt2 = try elu.Runtime.init(gpa);
        defer rt2.deinit();
        _ = try rt2.internSymbol("unrelated_sym_0");
        _ = try rt2.internSymbol("unrelated_sym_1");
        _ = try rt2.types.internNode(ty.F32);
        const dm = try rt2.create(try rt2.compile("0", null, &.{}), &.{}, .{});
        defer dm.close();
        const restored = try elu.graph.restore(gpa, dm, encoded);
        const sl = elu.heap.Arena.slots(restored.bits);
        try std.testing.expectEqualStrings("checkpoint", rt2.symbols.items[@intCast(sl[0])]);
        try std.testing.expectEqualStrings("hello-elu", elu.heap.Arena.bytes(sl[1]));
        try std.testing.expectEqual(@as(u64, 42), sl[2]);
    }
    try std.testing.expectError(error.MalformedGraph, elu.graph.restore(gpa, m, "BAD!"));
}

test "Slice D: compile all 15 std modules, run in-file tests, real fs & crypto via std, safe net handles" {
    const gpa = std.testing.allocator;
    var rt = try elu.Runtime.init(gpa);
    defer rt.deinit();
    var hc: host.HostCtx = .{ .io = std.testing.io, .gpa = gpa };
    defer hc.deinit();
    try host.registerAll(&rt, &hc);

    var in_file_passed: u64 = 0;
    for (host.std_modules) |mod| in_file_passed += try host.runInFileTests(&rt, mod.src);
    try std.testing.expect(in_file_passed >= 9);

    const sha_ok = try runExpr(&rt, "[let crypto [import :std :crypto]] [= [[get crypto :sha256] \"abc\"] \"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\"]");
    try std.testing.expectEqual(@as(u64, 1), sha_ok.val.bits);
    try std.testing.expectError(error.TypeMismatch, rt.compile("[bits 999 handle]", null, &.{}));

    const fs_ok = try runExpr(&rt,
        \\[let fs [import :std :fs]]
        \\[[get fs :write] "/tmp/elu_test_io.txt" "elu-fs-ok"]
        \\[let got [[get fs :read] "/tmp/elu_test_io.txt"]]
        \\[[get fs :remove] "/tmp/elu_test_io.txt"]
        \\[= got "elu-fs-ok"]
    );
    try std.testing.expectEqual(@as(u64, 1), fs_ok.val.bits);
    // Embedded NUL byte in POSIX path must be rejected cleanly
    try std.testing.expectEqual(@as(u64, 0), (try runExpr(&rt, "[let fs [import :std :fs]] [[get fs :exists] \"/tmp\x00/nope\"]")).val.bits);
}

test "Slice E: 6-boundary safety model (forged refs, OOM bombs, overflow, recursion, >64KiB strings)" {
    const gpa = std.testing.allocator;
    var rt = try elu.Runtime.init(gpa);
    defer rt.deinit();

    // 1. Forged-pointer bits cast rejected at compile time; valid equal-width scalar bits works
    try std.testing.expectError(error.TypeMismatch, rt.compile("[bits 0 text]", null, &.{}));
    try std.testing.expectError(error.TypeMismatch, rt.compile("[bits 12345 [vec u8]]", null, &.{}));
    try std.testing.expectEqual(@as(u64, 0x3ff0_0000_0000_0000), (try runExpr(&rt, "[bits 1.0 u64]")).val.bits);

    // 2. Overflow-safe copy & huge dynamic vec allocation rejected cleanly
    try std.testing.expectError(error.EluFailed, runExpr(&rt, "[let a [vec 4 0 i64]] [copy a 18446744073709551615 a 0 1]"));
    try std.testing.expectError(error.EluFailed, runExpr(&rt, "[vec 5000000000 0 i64]"));

    // 3. 32-byte ELUG v3 OOM-bomb header (nrecs = 0x10000000) rejected before allocation
    const Hdr = extern struct { magic: [4]u8, ver: u32, ntypes: u32, nsyms: u32, nrecs: u32, rty_idx: u32, rval: u64 };
    const bomb: Hdr = .{ .magic = "ELUG".*, .ver = 3, .ntypes = 1, .nsyms = 0, .nrecs = 0x1000_0000, .rty_idx = 0, .rval = 0 };
    const m = try rt.create(try rt.compile("0", null, &.{}), &.{}, .{});
    defer m.close();
    try std.testing.expectError(error.MalformedGraph, elu.graph.restore(gpa, m, std.mem.asBytes(&bomb)));

    // 4. Deeply nested untrusted source rejected without native C stack overflow
    var deep = try gpa.alloc(u8, 400);
    defer gpa.free(deep);
    for (0..200) |i| {
        deep[i] = '[';
        deep[399 - i] = ']';
    }
    try std.testing.expectError(error.SyntaxError, rt.compile(deep, null, &.{}));

    // 5. Unbounded non-tail recursion fails cleanly (StackOverflow / MemoryExhausted)
    try std.testing.expectError(error.EluFailed, runExpr(&rt, "[let boom [lambda [x i64] [+ 1 [boom [+ x 1]]] i64]] [boom 0]"));

    // 5b. Source-preserving functions: [cast fn text] + [view]/[restore] of live fn in state
    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[let f [lambda [x i64] [+ x 1] i64]] [= [cast f text] \"[lambda [x i64] [+ x 1] i64]\"]")).val.bits);
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[type St [node :n i64 :cb [fn [i64] i64]]] [let snap [view [node :n 41 :cb [lambda [x i64] [+ x 1] i64]]]] [let r [restore snap St]] [[get r :cb] [get r :n]]")).val.bits);
    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[type St [node :cb [fn [i64] i64]]] [let snap [view [node :cb [lambda [x i64] [+ x 1] i64]]]] [let r [restore snap St]] [= [cast [get r :cb] text] \"[lambda [x i64] [+ x 1] i64]\"]")).val.bits);

    // 6. >64 KiB string literal compiles & runs cleanly (64-bit length)
    const big_len: usize = 70_000;
    var big = try gpa.alloc(u8, big_len + 8);
    defer gpa.free(big);
    @memcpy(big[0..6], "[len \"");
    @memset(big[6 .. 6 + big_len], 'a');
    @memcpy(big[6 + big_len ..], "\"]");
    try std.testing.expectEqual(@as(u64, big_len), (try runExpr(&rt, big)).val.bits);
}

test "Slice F: live half-run child [view h] / [restore bytes handle], cross-runtime resume, hostile ELUM" {
    const gpa = std.testing.allocator;
    var rt = try elu.Runtime.init(gpa);
    defer rt.deinit();

    // 1. Mid-loop capture & resume in Elu (child mutates a [vec i64] via closure capturing `a`)
    const prog =
        \\[let h [spawn `
        \\  [let a [vec 100 0 i64]]
        \\  [let fill [lambda [i u64]
        \\    [when [< i [len a]]
        \\      [set a i [* [cast i i64] [cast i i64]]]
        \\      [fill [+ i 1]]]
        \\    void]]
        \\  [let sum [lambda [i u64 acc i64]
        \\    [if [< i [len a]] [sum [+ i 1] [+ acc [get a i]]] acc]
        \\    i64]]
        \\  [fill 0]
        \\  [sum 0 0]
        \\` nil 100000 1048576]]
        \\[let r1 [step h 250]]
        \\[case [get r1 :status]
        \\  [:ready
        \\    [let snap [view h]]
        \\    [let h2 [restore snap handle]]
        \\    [let r2 [step h2 100000]]
        \\    [cast [get r2 :val] i64]]
        \\  [else -1]]
    ;
    try std.testing.expectEqual(@as(u64, 328350), (try runExpr(&rt, prog)).val.bits);

    // 2. Cross-runtime restart (SQLite-style): capture mid-run in rt1, destroy rt1, resume in fresh rt2
    var snap: []u8 = undefined;
    {
        var rt1 = try elu.Runtime.init(gpa);
        defer rt1.deinit();
        const child_src =
            \\[let a [vec 100 0 i64]]
            \\[let fill [lambda [i u64]
            \\  [when [< i [len a]]
            \\    [set a i [* [cast i i64] [cast i i64]]]
            \\    [fill [+ i 1]]]
            \\  void]]
            \\[let sum [lambda [i u64 acc i64]
            \\  [if [< i [len a]] [sum [+ i 1] [+ acc [get a i]]] acc]
            \\  i64]]
            \\[fill 0]
            \\[sum 0 0]
        ;
        const cf = try rt1.compile(child_src, null, &.{});
        const ch = try rt1.create(cf, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 });
        defer ch.close();
        ch.grants = 0;
        const st1 = try ch.advance(250, null);
        try std.testing.expect(st1 == .ready);
        snap = try elu.graph.viewMachine(gpa, ch);
    }
    defer gpa.free(snap);
    {
        var rt2 = try elu.Runtime.init(gpa);
        defer rt2.deinit();
        _ = try rt2.internSymbol("shift_0");
        _ = try rt2.types.internNode(ty.F32);
        const parent = try rt2.create(try rt2.compile("0", null, &.{}), &.{}, .{ .fuel = 500_000, .bytes = 4 * 1024 * 1024 });
        defer parent.close();
        const cid = try elu.graph.restoreMachine(gpa, parent, snap);
        const ch2 = parent.getChild(cid).?;
        const st2 = try ch2.advance(100_000, null);
        try std.testing.expect(st2 == .done);
        try std.testing.expectEqual(@as(u64, 328350), st2.done.bits);
    }

    // 3. Hostile ELUM blobs rejected cleanly
    const parent = try rt.create(try rt.compile("0", null, &.{}), &.{}, .{});
    defer parent.close();
    try std.testing.expectError(error.MalformedGraph, elu.graph.restoreMachine(gpa, parent, "ELUMshort"));
    const MachHdr = extern struct { magic: [4]u8, ver: u32, fuel_left: u64, bytes_limit: u64, root_src_len: u32, nframes: u32, nslots: u32, ntypes: u32, nsyms: u32, nrecs: u32 };
    const bomb: MachHdr = .{ .magic = "ELUM".*, .ver = 1, .fuel_left = 1000, .bytes_limit = 65536, .root_src_len = 0, .nframes = 0x1000_0000, .nslots = 0, .ntypes = 0, .nsyms = 0, .nrecs = 0 };
    try std.testing.expectError(error.MalformedGraph, elu.graph.restoreMachine(gpa, parent, std.mem.asBytes(&bomb)));
}

test "Slice G: ?T optionals via [if/when [let x opt]], fallible restore, fenced raw strings, and isolated spawn vec/node env" {
    const gpa = std.testing.allocator;
    var rt = try elu.Runtime.init(gpa);
    defer rt.deinit();

    // 1. Scalar ?i64 and zero-overhead ref ?text via [if [let x opt]] and [when [let x opt]]
    try std.testing.expectEqual(@as(u64, 84), (try runExpr(&rt, "[let f [lambda [ok bool] [if ok 42 nil] ?i64]] [if [let x [f true]] [* x 2] 99]")).val.bits);
    try std.testing.expectEqual(@as(u64, 99), (try runExpr(&rt, "[let f [lambda [ok bool] [if ok 42 nil] ?i64]] [if [let x [f false]] [* x 2] 99]")).val.bits);
    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[let f [lambda [ok bool] [if ok \"hi\" nil] ?text]] [= [if [let s [f true]] s \"no\"] \"hi\"]")).val.bits);
    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[let f [lambda [ok bool] [if ok \"hi\" nil] ?text]] [= [if [let s [f false]] s \"no\"] \"no\"]")).val.bits);
    try std.testing.expectEqual(@as(u64, 1), (try runExpr(&rt, "[let f [lambda [ok bool] [if ok 7 nil] ?i64]] [= [f false] nil]")).val.bits);
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[let a [vec 1 0 i64]] [let f [lambda [ok bool] [if ok 42 nil] ?i64]] [when [let x [f true]] [set a 0 x]] [get a 0]")).val.bits);
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[let f [lambda [] 42 ?i64]] [if [let x [f]] x [fail :should-not-run]]")).val.bits);
    try std.testing.expectError(error.TypeMismatch, rt.compile("[let f [lambda [] 42 ?i64]] [+ [f] 1]", null, &.{}));

    // 2. Fallible [restore bytes ?T]: valid, nil, corrupt bytes, and wrong type all return ?T safely
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[let f [lambda [ok bool] [if ok 42 nil] ?i64]] [let s [view [f true]]] [if [let x [restore s ?i64]] x 0]")).val.bits);
    try std.testing.expectEqual(@as(u64, 99), (try runExpr(&rt, "[let f [lambda [ok bool] [if ok 42 nil] ?i64]] [let s [view [f false]]] [if [let x [restore s ?i64]] x 99]")).val.bits);
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt, "[let s [view 42]] [if [let x [restore s ?i64]] x 0]")).val.bits);
    try std.testing.expectEqual(@as(u64, 77), (try runExpr(&rt, "[if [let x [restore [cast \"BAD!\" [vec u8]] ?i64]] x 77]")).val.bits);
    try std.testing.expectEqual(@as(u64, 88), (try runExpr(&rt, "[let s [view \"not-an-int\"]] [if [let x [restore s ?i64]] x 88]")).val.bits);

    // 3. Nested multi-backtick raw strings (``...`` containing `...`)
    try std.testing.expectEqual(@as(u64, 42), (try runExpr(&rt,
        \\[let h [spawn ``[let inner [spawn `[+ 20 22]` nil 10000 65536]] [cast [get [step inner 10000] :val] i64]`` nil 50000 131072]]
        \\[cast [get [step h 50000] :val] i64]
    )).val.bits);

    // 4. Isolated vec/node passing in [spawn code env ...] (deep-copied via graph, parent mutation isolated)
    try std.testing.expectEqual(@as(u64, 11), (try runExpr(&rt,
        \\[let v [vec 4 7 i64]]
        \\[let h [spawn `[+ [get v 0] [cast [len v] i64]]` [node :v v] 10000 65536]]
        \\[set v 0 999]
        \\[cast [get [step h 10000] :val] i64]
    )).val.bits);

    // 5. Closed static safety boundaries
    try std.testing.expectError(error.TypeMismatch, rt.compile("[len 42]", null, &.{}));
    try std.testing.expectError(error.TypeMismatch, rt.compile("[copy 42 0 42 0 1]", null, &.{}));
    try std.testing.expectError(error.TypeMismatch, rt.compile("[+ 1 2 3]", null, &.{}));
    try std.testing.expectError(error.TypeMismatch, rt.compile("[spawn `[+ 1 1]` 42 1000 65536]", null, &.{}));
    {
        const bf = try rt.compile("[fail]", null, &.{});
        const bm = try rt.create(bf, &.{}, .{});
        defer bm.close();
        const bres = try bm.advance(10_000, null);
        try std.testing.expect(bres == .failed);
        try std.testing.expectEqualStrings("explicit fail", bres.failed.reason);
    }
}
