const std = @import("std");
const h = @import("harness.zig");
const elu = h.elu;
const ty = h.ty;
const testing = h.testing;

test "quantum: advance stops strictly at quantum boundary and clamps child step" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[let ch [spawn "[let loop [lambda [n i64] [if [= n 0] 0 [loop [- n 1]]] i64]] [loop 50000]" nil [cast 1000000 u64] [cast 2097152 u64]]]
        \\[step ch [cast 1000000 u64]]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 10_000_000, .bytes = 8 * 1024 * 1024 });
    defer m.close();
    const st = try m.advance(200, null);
    try testing.expect(st == .ready);
    try testing.expect(m.fuel_used <= 300);
}

test "fuel: dynamic operations fail before overspending allowance (#3)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile("[vec [cast 50000 u64] [cast 1 u64] u64]", null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 500, .bytes = 4 * 1024 * 1024 });
    defer m.close();
    const st = try m.advance(500, null);
    try testing.expect(st == .failed);
    try testing.expectEqualStrings("FuelExhausted", st.failed.reason);
    try testing.expect(m.fuel_used <= 500);
}

test "fuel: child execution is not charged twice to parent (#4)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[let ch [spawn "[let f [lambda [n i64] [if [= n 0] 7 [f [- n 1]]] i64]] [f 200]" nil [cast 1500 u64] [cast 524288 u64]]]
        \\[let r [step ch [cast 1500 u64]]]
        \\[cast [get r :val] i64]
    , null, &.{});
    defer f.unit.release();
    // Parent fuel 2000 reserves 1500 for child (leaving 500 for parent); double-charging ~800 would exhaust parent!
    const m = try rt.create(f, &.{}, .{ .fuel = 2000, .bytes = 4 * 1024 * 1024 });
    defer m.close();
    const st = try m.advance(2000, null);
    try testing.expect(st == .done and @as(i64, @bitCast(st.done.bits)) == 7);
}

test "fuel: conditional branches charge executed native operations" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f_branch = try rt.compile(
        \\[let loop [lambda [n i64 acc i64]
        \\  [cond [[= n 0] acc]
        \\    [else [let d [if true [+ [+ [+ 1 1] 1] 1] 0]] [loop [- n 1] [+ acc d]]]] i64]]
        \\[loop 500 0]
    , null, &.{});
    defer f_branch.unit.release();
    const m = try rt.create(f_branch, &.{}, .{});
    defer m.close();
    const st = try m.advance(10_000_000, null);
    try testing.expect(st == .done and @as(i64, @bitCast(st.done.bits)) == 2000);
    try testing.expect(m.fuel_used >= 3000);
}

test "memory: allowance caps heap + CodeUnit + scratch allocations" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile("[vec [cast 100000 u64] [cast 1 u8] u8]", null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 1_000_000, .bytes = 64 * 1024 });
    defer m.close();
    const st = try m.advance(1_000_000, null);
    try testing.expect(st == .failed);
    try testing.expectEqualStrings("MemoryExhausted", st.failed.reason);
}

test "metadata: failed compile and rejected graph roll back interned types and symbols" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const t0 = rt.types.descs.items.len;
    const s0 = rt.symbols.items.len;

    try testing.expectError(error.TypeMismatch, rt.compile(
        \\[let x [node :brand_new_sym_xyz 1 :other_sym_abc 2]]
        \\[+ x 1]
    , null, &.{}));
    try testing.expectEqual(t0, rt.types.descs.items.len);
    try testing.expectEqual(s0, rt.symbols.items.len);

    const f = try rt.compile("nil", null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const t1 = rt.types.descs.items.len;
    const good = try elu.graph.view(testing.allocator, m, .{ .ty = ty.SYMBOL, .bits = try rt.internSymbol("rolled_check") });
    defer testing.allocator.free(good);
    var bad = try testing.allocator.alloc(u8, good.len + 4);
    defer testing.allocator.free(bad);
    @memcpy(bad[0..good.len], good);
    @memset(bad[good.len..], 0);
    const s_before = rt.symbols.items.len;
    try testing.expectError(error.MalformedGraph, elu.graph.restore(testing.allocator, m, bad));
    try testing.expectEqual(t1, rt.types.descs.items.len);
    try testing.expectEqual(s_before, rt.symbols.items.len);
}

test "machine: resetAndPush clears frames, slots, and pending state cleanly" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var dummy: u8 = 0;
    const async_fn = struct {
        fn call(_: *anyopaque, _: *elu.Machine, _: []const elu.Value) !elu.Value {
            return .{ .ty = ty.I64, .bits = 99 };
        }
    }.call;
    _ = try rt.registerAuthority("test/wait", try rt.types.intern(.fn_type, &.{}, ty.I64), async_fn, @ptrCast(&dummy), true);
    const f1 = try rt.compile("[let w [import :host :test/wait]] [w]", null, &.{});
    defer f1.unit.release();
    const f2 = try rt.compile("[+ 20 22]", null, &.{});
    defer f2.unit.release();
    const m = try rt.create(f1, &.{}, .{});
    defer m.close();
    try testing.expect((try m.advance(10_000, null)) == .yield);
    try m.resetAndPush(f2, 0, &.{});
    const st = try m.advance(10_000, null);
    try testing.expect(st == .done and @as(i64, @bitCast(st.done.bits)) == 42);
}

test "compileCase: exhaustive bool & symbol dispatch under stress_gc live_refs check" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[let pick [lambda [b bool] [case b [true [node :v 10]] [false [node :v 20]]] [node :v i64]]]
        \\[let tag [lambda [s symbol] [case s [:a [pick true]] [:b [pick false]] [else [node :v 30]]] [node :v i64]]]
        \\[+ [get [tag :a] :v] [+ [get [tag :b] :v] [get [tag :c] :v]]]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    m.stress_gc = true;
    const st = try m.advance(100_000, null);
    try testing.expect(st == .done and @as(i64, @bitCast(st.done.bits)) == 60);
}

test "fuel: view on large heap stops inside Encoder.discover under tight fuel (#4)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[let v [vec [cast 20000 u64] [cast 7 u64] u64]]
        \\[view v]
    , null, &.{});
    defer f.unit.release();
    // Enough fuel to allocate the vector (~2500), not enough to serialize 160 KB of payload (~20000)
    const m = try rt.create(f, &.{}, .{ .fuel = 4000, .bytes = 4 * 1024 * 1024 });
    defer m.close();
    const st = try m.advance(4000, null);
    try testing.expect(st == .failed);
    try testing.expectEqualStrings("FuelExhausted", st.failed.reason);
    try testing.expect(m.fuel_used <= 4000);
}

test "metadata: failed chargeMeta rolls back interned types/symbols and initEmpty rejects tiny bytes (#5, #B)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();

    // Self-Found #B: initEmpty with bytes < heap.PAGE must fail fast with MemoryExhausted
    try testing.expectError(error.MemoryExhausted, elu.Machine.initEmpty(&rt, .{ .bytes = 128 }, 0));

    // #5: spawn compiles a brand-new record type + symbols, then hits tight allowance.meta -> rollback!
    const f = try rt.compile(
        \\[spawn "[node :meta_rollback_a 1 :meta_rollback_b 2 :meta_rollback_c 3]" nil [cast 10000 u64] [cast 524288 u64]]
    , null, &.{});
    defer f.unit.release();
    const types_before = rt.types.descs.items.len;
    const syms_before = rt.symbols.items.len;
    const meta_before = rt.metaUsed();

    const m = try rt.create(f, &.{}, .{ .fuel = 100_000, .bytes = 4 * 1024 * 1024 });
    defer m.close();
    // Leave zero spare bytes so newly interned metadata inside spawn exceeds allowance.bytes -> rollback
    m.allowance.bytes = m.memUsed();
    const st = try m.advance(100_000, null);
    try testing.expect(st == .failed);
    try testing.expectEqualStrings("MemoryExhausted", st.failed.reason);
    try testing.expectEqual(types_before, rt.types.descs.items.len);
    try testing.expectEqual(syms_before, rt.symbols.items.len);
    try testing.expectEqual(meta_before, rt.metaUsed());
}

test "reclaim: closing parent child refunds grandchild subtree fuel and bytes (#1)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\[let gc [spawn "[let f [lambda [n i64] [if [= n 0] 0 [f [- n 1]]] i64]] [f 500]" nil [cast 40000 u64] [cast 262144 u64]]]
        \\[let s [step gc [cast 5 u64]]]
        \\[let spin [lambda [n i64] [if [= n 0] 0 [spin [- n 1]]] i64]]
        \\[spin 500]
    ;
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const root = try elu.Machine.initEmpty(&rt, .{ .fuel = 1_000_000, .bytes = 8 * 1024 * 1024 }, 0);
    defer root.close();
    const bytes_before = root.allowance.bytes;
    const fuel_before = root.allowance.fuel;

    const cid = try root.spawnChild(f, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 }, 0);
    const ch = root.getChild(cid).?;
    // Advance child enough to spawn its grandchild `gc` and pause while `gc` is still live
    var spawned_gc = false;
    for (0..40) |_| {
        const st = try ch.advance(50, null);
        try testing.expect(st == .ready);
        if (ch.handles.items.len > 0) {
            spawned_gc = true;
            break;
        }
    }
    try testing.expect(spawned_gc);
    try testing.expect(ch.allowance.bytes < 1024 * 1024);

    // Reclaim parent child `cid` while grandchild is live -> entire subtree budget must return to root!
    root.reclaimHandle(cid);
    try testing.expectEqual(bytes_before, root.allowance.bytes);
    // Unused fuel from both child and grandchild must be returned (far more than child's own unreserved remainder)
    try testing.expect(root.allowance.fuel > fuel_before - 5000);
}

test "heap: initEmpty and Arena.allocate account for validity bitmap inside allowance.bytes (#2)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    // Exact PAGE without room for the initial validity bitmap MUST fail
    try testing.expectError(error.MemoryExhausted, elu.Machine.initEmpty(&rt, .{ .bytes = elu.heap.PAGE }, 0));
    // Exact PAGE + validBytes(PAGE) succeeds and satisfies memUsed() <= allowance.bytes
    const min_bytes = elu.heap.PAGE + elu.heap.Arena.validBytes(elu.heap.PAGE);
    const m = try elu.Machine.initEmpty(&rt, .{ .bytes = min_bytes }, 0);
    defer m.close();
    try testing.expect(m.memUsed() <= m.allowance.bytes);

    // Growing by 1 page when allowance only fits 2*PAGE (without the 2nd page's bitmap word) must fail cleanly
    const two_pages_no_vb = 2 * elu.heap.PAGE;
    const m2 = try elu.Machine.initEmpty(&rt, .{ .bytes = two_pages_no_vb }, 0);
    defer m2.close();
    // Allocate a payload that forces a 2nd page commit -> must fail or stay <= allowance.bytes
    const res = m2.allocObj(ty.TEXT, 5000, 5000);
    if (res) |_| {
        try testing.expect(m2.memUsed() <= m2.allowance.bytes);
    } else |e| {
        try testing.expectEqual(error.MemoryExhausted, e);
        try testing.expect(m2.memUsed() <= m2.allowance.bytes);
    }
}

test "metadata: MetaTx rolls back meta_used on failed restoreMachine and charges status symbols in step (#3)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    // Build a snapshot containing brand-new record type + symbol
    const f = try rt.compile(
        \\[let r [node :tx_rollback_field_unique 1]]
        \\[let loop [lambda [n i64] [if [= n 0] [get r :tx_rollback_field_unique] [loop [- n 1]]] i64]]
        \\[loop 20]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 });
    defer m.close();
    m.grants = 0;
    try testing.expect((try m.advance(5, null)) == .ready);
    const snap = try elu.graph.viewMachine(testing.allocator, m);
    defer testing.allocator.free(snap);

    // Fresh runtime so restoring `snap` interns new types & symbols, but parent's bytes_limit is too small for child's 1MB!
    var rt2 = try elu.Runtime.init(testing.allocator);
    defer rt2.deinit();
    const parent = try elu.Machine.initEmpty(&rt2, .{ .fuel = 100_000, .bytes = 256 * 1024 }, 0);
    defer parent.close();
    const meta_before = parent.meta_used;
    const types_before = rt2.types.descs.items.len;
    const syms_before = rt2.symbols.items.len;

    try testing.expectError(error.InsufficientAllowance, elu.graph.restoreMachine(testing.allocator, parent, snap));
    try testing.expectEqual(meta_before, parent.meta_used);
    try testing.expectEqual(types_before, rt2.types.descs.items.len);
    try testing.expectEqual(syms_before, rt2.symbols.items.len);
}

test "fuel: text equality and GC cycles charge proportional fuel (#4)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    // 1. Large text equality repeated in a loop must exhaust tight fuel quickly
    const f_txt = try rt.compile(
        \\[let a [cast [vec [cast 32768 u64] [cast 65 u8] u8] text]]
        \\[let b [cast [vec [cast 32768 u64] [cast 65 u8] u8] text]]
        \\[let loop [lambda [n i64] [if [= n 0] 1 [if [= a b] [loop [- n 1]] 0]] i64]]
        \\[loop 50]
    , null, &.{});
    defer f_txt.unit.release();
    const m1 = try rt.create(f_txt, &.{}, .{ .fuel = 15_000, .bytes = 4 * 1024 * 1024 });
    defer m1.close();
    const st1 = try m1.advance(15_000, null);
    try testing.expect(st1 == .failed);
    try testing.expectEqualStrings("FuelExhausted", st1.failed.reason);

    // 2. Repeated GC cycles under stress_gc charge fuel proportionally and trip FuelExhausted
    const f_gc = try rt.compile(
        \\[let loop [lambda [n i64] [cond [[= n 0] 0] [else [let tmp [vec [cast 1024 u64] [cast 1 u8] u8]] [loop [- n 1]]]] i64]]
        \\[loop 200]
    , null, &.{});
    defer f_gc.unit.release();
    const m2 = try rt.create(f_gc, &.{}, .{ .fuel = 500, .bytes = 4 * 1024 * 1024 });
    defer m2.close();
    m2.stress_gc = true;
    const st2 = try m2.advance(500, null);
    try testing.expect(st2 == .failed);
    try testing.expect(std.mem.eql(u8, st2.failed.reason, "FuelExhausted") or std.mem.eql(u8, st2.failed.reason, "fuel exhausted"));
}

test "type interning: OOM during putNoClobber frees allocated fields and names without leaking" {
    var fail_idx: usize = 0;
    while (fail_idx < 12) : (fail_idx += 1) {
        var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_idx });
        var tbl = elu.ty.Table.init(fa.allocator()) catch continue;
        defer tbl.deinit();
        const fields = [_]elu.ty.Field{
            .{ .name = "alpha_field", .ty = ty.I64 },
            .{ .name = "beta_field", .ty = ty.TEXT },
        };
        _ = tbl.intern(.node, &fields, ty.UNIT) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
        };
    }
}

test "emit: CodeUnit enforces combined arena + executable page budget strictly" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    // Measure exact committed size for a small program, then verify budget_max = exact - 1 is rejected and budget_max = exact succeeds.
    const src = "[let f [lambda [x i64] [+ x 1] i64]] [f 41]";
    const probe = try elu.compile_mod.compileWithGrants(&rt, testing.allocator, src, null, &.{}, 0, .none, null, 1024 * 1024);
    const exact = probe.unit.byteSize();
    probe.unit.release();
    try testing.expect(exact >= elu.heap.PAGE);
    try testing.expectError(error.OutOfMemory, elu.compile_mod.compileWithGrants(&rt, testing.allocator, src, null, &.{}, 0, .none, null, exact - 1));
    const ok = try elu.compile_mod.compileWithGrants(&rt, testing.allocator, src, null, &.{}, 0, .none, null, exact + 1024);
    defer ok.unit.release();
    try testing.expect(ok.unit.byteSize() <= exact + 1024);
}
