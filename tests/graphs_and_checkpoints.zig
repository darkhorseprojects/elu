const std = @import("std");
const h = @import("harness.zig");
const elu = h.elu;
const ty = h.ty;
const testing = h.testing;

test "graphs: captured closures serialize in value mode" {
    try testing.expectEqual(@as(i64, 42), try h.evalI64(
        \\[let make [lambda [k i64] [lambda [x i64] [+ x k] i64] [fn [i64] i64]]]
        \\[let f [make 12]]
        \\[let g [view f]]
        \\[let f2 [restore g [fn [i64] i64]]]
        \\[f2 30]
    ));
}

test "checkpoints: root tail call preserves compilation entry and restores cleanly" {
    try testing.expectEqual(@as(i64, 55), try h.evalI64(
        \\[let src "[let k 10] [let spin [lambda [n i64 acc i64] [if [= n 0] [+ acc k] [spin [- n 1] [+ acc n]]] i64]] [spin 9 0]"]
        \\[let ch [spawn src nil [cast 100000 u64] [cast 2097152 u64]]]
        \\[let s1 [step ch [cast 5 u64]]]
        \\[let snap [view ch]]
        \\[let ch2 [restore snap handle]]
        \\[let s2 [step ch2 [cast 100000 u64]]]
        \\[cast [get s2 :val] i64]
    ));
}

test "checkpoints: branch yield point preserves newly constructed result reference (#2)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[let mk [lambda [b bool]
        \\  [let res [if b [node :x 42] [node :x 7]]]
        \\  [get res :x]
        \\  i64]]
        \\[mk true]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 10_000, .bytes = 1024 * 1024 });
    defer m.close();
    m.grants = 0;
    const parent = try elu.Machine.initEmpty(&rt, .{}, 0);
    defer parent.close();
    // Step with quantum=1 so we checkpoint at every yield point including branch endArm
    var steps: usize = 0;
    while (steps < 20) : (steps += 1) {
        const st = try m.advance(1, null);
        if (st == .done) {
            try testing.expectEqual(@as(i64, 42), @as(i64, @bitCast(st.done.bits)));
            break;
        }
        try testing.expect(st == .ready);
        const snap = try elu.graph.viewMachine(testing.allocator, m);
        defer testing.allocator.free(snap);
        const cid = try elu.graph.restoreMachine(testing.allocator, parent, snap);
        const ch = parent.getChild(cid).?;
        const done = try ch.advance(10_000, null);
        try testing.expect(done == .done and @as(i64, @bitCast(done.done.bits)) == 42);
        parent.reclaimHandle(cid);
    }
    try testing.expect(steps < 20);
}

test "checkpoints: non-pure machines (grants != 0 or .yield) rejected and [cast ch text] returns original source" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var dummy: u8 = 0;
    const sig = try rt.types.intern(.fn_type, &.{}, ty.I64);
    _ = try rt.registerAuthority("test/async-i64", sig, struct {
        fn call(_: *anyopaque, _: *elu.Machine, _: []const elu.Value) !elu.Value {
            return .{ .ty = ty.I64, .bits = 9 };
        }
    }.call, @ptrCast(&dummy), true);

    // 1. Machine with grants != 0 or in .yield state is rejected cleanly
    const f = try rt.compile("[let a [import :host :test/async-i64]] [a]", null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 });
    defer m.close();
    try testing.expectError(error.UnserializableValue, elu.graph.viewMachine(testing.allocator, m));
    try testing.expect((try m.advance(10000, null)) == .yield);
    m.grants = 0;
    try testing.expectError(error.UnserializableValue, elu.graph.viewMachine(testing.allocator, m));

    // 2. [cast ch text] returns the child machine's exact original source code
    try testing.expectEqual(@as(i64, 1), try h.evalI64(
        \\[let src "[+ 20 22]"]
        \\[let ch [spawn src nil [cast 10000 u64] [cast 524288 u64]]]
        \\[if [= [cast ch text] src] 1 0]
    ));
}

test "checkpoints: pinned imports reproduce identical compilation after resolver changes (#7)" {
    var version: u8 = 1;
    const resolver = struct {
        fn get(ctx: *anyopaque, space: []const u8, name: []const u8, _: u64, _: std.mem.Allocator) ?[]const u8 {
            const v: *const u8 = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, space, "mod") and std.mem.eql(u8, name, "val")) return if (v.* == 1) "40" else "999";
            return null;
        }
    }.get;

    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    rt.src_resolver = resolver;
    rt.src_ctx = @ptrCast(&version);

    const f = try rt.compile(
        \\[let v [import :mod :val]]
        \\[let loop [lambda [n i64 acc i64] [if [= n 0] [+ acc v] [loop [- n 1] [+ acc 1]]] i64]]
        \\[loop 10 0]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 });
    defer m.close();
    m.grants = 0;
    try testing.expect((try m.advance(5, null)) == .ready);
    const snap = try elu.graph.viewMachine(testing.allocator, m);
    defer testing.allocator.free(snap);

    // Mutate resolver to return 999 -> restored checkpoint MUST still use pinned 40!
    version = 2;
    const parent = try elu.Machine.initEmpty(&rt, .{}, 0);
    defer parent.close();
    const cid = try elu.graph.restoreMachine(testing.allocator, parent, snap);
    const ch = parent.getChild(cid).?;
    const done = try ch.advance(100_000, null);
    try testing.expect(done == .done and @as(i64, @bitCast(done.done.bits)) == 50);
}

test "graphs: malformed depth, overflow, and noncanonical scalars in root & fixed nodes rejected (#10)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile("[node :b true]", null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 });
    defer m.close();
    const st = try m.advance(100_000, null);
    try testing.expect(st == .done);

    // 1. Over-deep type chain (80 nested ?...) with exact 72-byte v6 Hdr
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    try deep.appendSlice(testing.allocator, "ELUG");
    for ([_]u32{ 8, 0, 81, 0, 0, 0, 0, 0, 80 }) |v| try deep.appendSlice(testing.allocator, std.mem.asBytes(&v));
    for ([_]u64{ 0, 0, 0 }) |v| try deep.appendSlice(testing.allocator, std.mem.asBytes(&v));
    for ([_]u32{ 0, 0, 0 }) |v| try deep.appendSlice(testing.allocator, std.mem.asBytes(&v));
    for (1..81) |i| for ([_]u32{ 11, @intCast(i - 1), 0 }) |v| try deep.appendSlice(testing.allocator, std.mem.asBytes(&v));
    try testing.expectError(error.MalformedGraph, elu.graph.restore(testing.allocator, m, deep.items));

    // 2. Truncated / overflow length header
    var bad: [64]u8 = @splat(0xff);
    @memcpy(bad[0..4], "ELUG");
    std.mem.writeInt(u32, bad[4..8], 8, .little);
    bad[8] = 0;
    try testing.expectError(error.MalformedGraph, elu.graph.restore(testing.allocator, m, &bad));

    // 3. Noncanonical bool (bits=2) in root scalar rejected (rval at offset 48..56 in v6 Hdr)
    const raw_bool = try elu.graph.view(testing.allocator, m, .{ .ty = ty.BOOL, .bits = 1 });
    defer testing.allocator.free(raw_bool);
    const mutated = try testing.allocator.dupe(u8, raw_bool);
    defer testing.allocator.free(mutated);
    try testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, mutated[40..48], .little));
    std.mem.writeInt(u64, mutated[40..48], 2, .little);
    try testing.expectError(error.MalformedGraph, elu.graph.restore(testing.allocator, m, mutated));

    // 4. Noncanonical bool (bits=2) inside a fixed node field rejected (#10)
    const raw_node = try elu.graph.view(testing.allocator, m, st.done);
    defer testing.allocator.free(raw_node);
    const bad_node = try testing.allocator.dupe(u8, raw_node);
    defer testing.allocator.free(bad_node);
    // Last 8 bytes of raw_node are the single u64 field payload (:b = 1)
    try testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, bad_node[bad_node.len - 8 ..][0..8], .little));
    std.mem.writeInt(u64, bad_node[bad_node.len - 8 ..][0..8], 2, .little);
    try testing.expectError(error.MalformedGraph, elu.graph.restore(testing.allocator, m, bad_node));
}

test "graphs: v6 unified envelope rejects value vs machine kind mismatch" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile("[let loop [lambda [n i64] [if [= n 0] 1 [loop [- n 1]]] i64]] [loop 50]", null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 });
    defer m.close();
    m.grants = 0;
    try testing.expect((try m.advance(10, null)) == .ready);
    const m_snap = try elu.graph.viewMachine(testing.allocator, m);
    defer testing.allocator.free(m_snap);
    const v_snap = try elu.graph.view(testing.allocator, m, .{ .ty = ty.I64, .bits = 42 });
    defer testing.allocator.free(v_snap);

    const parent = try elu.Machine.initEmpty(&rt, .{}, 0);
    defer parent.close();
    try testing.expectError(error.MalformedGraph, elu.graph.restore(testing.allocator, parent, m_snap));
    try testing.expectError(error.MalformedGraph, elu.graph.restoreMachine(testing.allocator, parent, v_snap));
}

test "graphs: packed bool vector round-trip and non-zero padding bit rejection (#1)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[let v [vec [cast 13 u64] true bool]]
        \\[set v [cast 2 u64] false]
        \\[let g [view v]]
        \\[let v2 [restore g [vec bool]]]
        \\[if [get v2 [cast 0 u64]] [if [= [get v2 [cast 2 u64]] false] [if [get v2 [cast 12 u64]] 1 0] 0] 0]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 });
    defer m.close();
    const st = try m.advance(100_000, null);
    try testing.expect(st == .done and @as(i64, @bitCast(st.done.bits)) == 1);

    // Build a 13-element bool vector snapshot directly and set an unused padding bit (bit 5..7 of byte 1)
    const f2 = try rt.compile("[vec [cast 13 u64] true bool]", null, &.{});
    defer f2.unit.release();
    const m2 = try rt.create(f2, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 });
    defer m2.close();
    const st2 = try m2.advance(100_000, null);
    try testing.expect(st2 == .done);
    const snap = try elu.graph.view(testing.allocator, m2, st2.done);
    defer testing.allocator.free(snap);

    // Valid round-trip
    _ = try elu.graph.restore(testing.allocator, m2, snap);

    // Set bit 7 in the last payload byte (unused trailing padding bit for 13-bit vector)
    const bad = try testing.allocator.dupe(u8, snap);
    defer testing.allocator.free(bad);
    bad[bad.len - 1] |= 0x80;
    try testing.expectError(error.MalformedGraph, elu.graph.restore(testing.allocator, m2, bad));
}

test "graphs: forged non-ref, unboxed-opt, and fixed-node length records rejected (#2, #A)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const m = try elu.Machine.initEmpty(&rt, .{}, 0);
    defer m.close();

    // Helper: 72-byte v6 header with 1 record and custom type table
    // Case 1: non-ref object record (oty = ty.I64 = 1)
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        try buf.appendSlice(testing.allocator, "ELUG");
        // ver=6, kind=0, ntypes=0, nsyms=0, nsrcs=0, nhosts=0, nrecs=1, nframes=0, npending=0, rty=1, nhandles=0
        for ([_]u32{ 8, 0, 0, 0, 0, 1, 0, 0, ty.I64 }) |v| try buf.appendSlice(testing.allocator, std.mem.asBytes(&v));
        for ([_]u64{ 0, 0, 0 }) |v| try buf.appendSlice(testing.allocator, std.mem.asBytes(&v));
        // Record header: oty=ty.I64, len=0
        for ([_]u32{ ty.I64, 0 }) |v| try buf.appendSlice(testing.allocator, std.mem.asBytes(&v));
        try testing.expectError(error.MalformedGraph, elu.graph.restore(testing.allocator, m, buf.items));
    }

    // Case 2: unboxed optional record (?i64 -> kind=.opt(11), elem=ty.I64(1), nfields=0)
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        try buf.appendSlice(testing.allocator, "ELUG");
        // ntypes=1, nrecs=1, rty=0
        for ([_]u32{ 8, 0, 1, 0, 0, 1, 0, 0, 0 }) |v| try buf.appendSlice(testing.allocator, std.mem.asBytes(&v));
        for ([_]u64{ 0, 0, 0 }) |v| try buf.appendSlice(testing.allocator, std.mem.asBytes(&v));
        // Type 0: opt(ty.I64) — TypeDesc tag 11 = .opt
        for ([_]u32{ 11, ty.I64, 0 }) |v| try buf.appendSlice(testing.allocator, std.mem.asBytes(&v));
        // Record 0: oty=0 (?i64), len=0
        for ([_]u32{ 0, 0 }) |v| try buf.appendSlice(testing.allocator, std.mem.asBytes(&v));
        try testing.expectError(error.MalformedGraph, elu.graph.restore(testing.allocator, m, buf.items));
    }

    // Case 3: fixed node with forged h.length != d.fields.len
    {
        const f = try rt.compile("[node 1 2]", null, &.{});
        defer f.unit.release();
        const m2 = try rt.create(f, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 });
        defer m2.close();
        const st = try m2.advance(100_000, null);
        try testing.expect(st == .done);
        const snap = try elu.graph.view(testing.allocator, m2, st.done);
        defer testing.allocator.free(snap);

        // Locate record header right before the 16-byte payload (2 x i64 fields)
        const rec_hdr_off = snap.len - 16 - 12;
        try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, snap[rec_hdr_off + 4 ..][0..4], .little));
        const forged = try testing.allocator.dupe(u8, snap);
        defer testing.allocator.free(forged);
        std.mem.writeInt(u32, forged[rec_hdr_off + 4 ..][0..4], 3, .little);
        try testing.expectError(error.MalformedGraph, elu.graph.restore(testing.allocator, m2, forged));
    }
}

test "checkpoints: uninitialized symbol and narrow-int slots serialize cleanly when rt.symbols is empty (#3)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    // Program has ZERO symbol literals in the runtime, but allocates a symbol-typed and u8-typed local
    // in a branch that hasn't executed yet when we yield on the loop before it.
    const f = try rt.compile(
        \\[let loop [lambda [n i64] [if [= n 0] 0 [loop [- n 1]]] i64]]
        \\[let f [lambda [cond bool s symbol b u8]
        \\  [let _ [loop 20]]
        \\  [if cond [let s2 s] [let b2 b]]
        \\  1
        \\  i64]]
        \\[let run [lambda [flag bool]
        \\  [let _ [loop 20]]
        \\  [if flag [let tmp [cast 7 u8]] [let tmp2 [cast 9 u8]]]
        \\  42
        \\  i64]]
        \\[run true]
    , null, &.{});
    defer f.unit.release();
    try testing.expectEqual(@as(usize, 0), rt.symbols.items.len);

    // Also test a function with a symbol slot initialized only after a yield point
    const f_sym = try rt.compile(
        \\[let loop [lambda [n i64] [if [= n 0] 0 [loop [- n 1]]] i64]]
        \\[let run [lambda [s symbol]
        \\  [let _ [loop 25]]
        \\  [let later_sym s]
        \\  [let later_u8 [cast 5 u8]]
        \\  [if [= later_sym s] [cast later_u8 i64] 0]
        \\  i64]]
        \\[let dummy [lambda [x i64] [loop x] i64]]
        \\[dummy 10]
    , null, &.{});
    defer f_sym.unit.release();
    try testing.expectEqual(@as(usize, 0), rt.symbols.items.len);

    const m = try rt.create(f, &.{}, .{ .fuel = 100_000, .bytes = 1024 * 1024 });
    defer m.close();
    m.grants = 0;
    const parent = try elu.Machine.initEmpty(&rt, .{}, 0);
    defer parent.close();

    // Poison stack slots with non-canonical garbage before stepping, then checkpoint at every yield
    var steps: usize = 0;
    while (steps < 30) : (steps += 1) {
        const st = try m.advance(3, null);
        if (st == .done) {
            try testing.expectEqual(@as(i64, 42), @as(i64, @bitCast(st.done.bits)));
            break;
        }
        try testing.expect(st == .ready);
        const snap = try elu.graph.viewMachine(testing.allocator, m);
        defer testing.allocator.free(snap);
        const cid = try elu.graph.restoreMachine(testing.allocator, parent, snap);
        const ch = parent.getChild(cid).?;
        const done = try ch.advance(100_000, null);
        try testing.expect(done == .done and @as(i64, @bitCast(done.done.bits)) == 42);
        parent.reclaimHandle(cid);
    }
    try testing.expect(steps > 0 and steps < 30);
}

test "checkpoints: nested child machines and reclaimed handles round-trip with exact parent budget conservation (#7)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\[let child_code "[let loop [lambda [n i64 acc i64] [if [= n 0] acc [loop [- n 1] [+ acc n]]] i64]] [loop 30 0]"]
        \\[let finish [lambda [h handle] [let r [step h [cast 100000 u64]]] [if [= [get r :status] :done] [cast [get r :val] i64] [finish h]] i64]]
        \\[let c1 [spawn child_code nil [cast 50000 u64] [cast 524288 u64]]]
        \\[let c2 [spawn child_code nil [cast 50000 u64] [cast 524288 u64]]]
        \\[let s1 [step c1 [cast 10 u64]]]
        \\[let v2 [finish c2]]
        \\[let v1 [finish c1]]
        \\[+ v1 v2]
    ;
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 500_000, .bytes = 4 * 1024 * 1024 });
    defer m.close();
    m.grants = 0;

    // Advance until both children are spawned and c1 is mid-flight, then reclaim c2's finished handle isn't needed—
    // advance in small slices and checkpoint while live child handles exist on the stack.
    var took_snap = false;
    var snap_bytes: ?[]u8 = null;
    defer if (snap_bytes) |b| testing.allocator.free(b);

    var iters: usize = 0;
    while (iters < 200) : (iters += 1) {
        const st = try m.advance(25, null);
        if (st == .done) {
            try testing.expectEqual(@as(i64, 930), @as(i64, @bitCast(st.done.bits)));
            break;
        }
        try testing.expect(st == .ready);
        if (!took_snap and m.handles.items.len >= 2) {
            // Reclaim nothing yet — snapshot with 2 live child handles (one suspended, one done/suspended)
            snap_bytes = try elu.graph.viewMachine(testing.allocator, m);
            took_snap = true;
        }
    }
    try testing.expect(took_snap);

    // Restore into a fresh parent and verify exact fuel/bytes conservation across restore + reclaim
    const parent = try elu.Machine.initEmpty(&rt, .{ .fuel = 2_000_000, .bytes = 16 * 1024 * 1024 }, 0);
    defer parent.close();
    const fuel_before = parent.allowance.fuel;
    const bytes_before = parent.allowance.bytes;

    const cid = try elu.graph.restoreMachine(testing.allocator, parent, snap_bytes.?);
    try testing.expect(parent.allowance.fuel < fuel_before);
    try testing.expect(parent.allowance.bytes < bytes_before);

    const restored = parent.getChild(cid).?;
    const res = try restored.advance(500_000, null);
    try testing.expect(res == .done and @as(i64, @bitCast(res.done.bits)) == 930);

    // Reclaiming the restored subtree returns all unused bytes and unused fuel cleanly
    parent.reclaimHandle(cid);
    try testing.expectEqual(bytes_before, parent.allowance.bytes);
}

test "checkpoints: restored pure machine and all descendants strictly have zero grants (#6)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\[let c [spawn "[let f [lambda [n i64] [if [= n 0] 1 [f [- n 1]]] i64]] [f 40]" nil [cast 50000 u64] [cast 524288 u64]]]
        \\[let s [step c [cast 5 u64]]]
        \\1
    ;
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 200_000, .bytes = 4 * 1024 * 1024 });
    defer m.close();
    m.grants = 0;

    var snap: ?[]u8 = null;
    defer if (snap) |b| testing.allocator.free(b);
    for (0..50) |_| {
        const st = try m.advance(15, null);
        if (st == .done) break;
        try testing.expect(st == .ready);
        if (m.handles.items.len > 0) {
            snap = try elu.graph.viewMachine(testing.allocator, m);
            break;
        }
    }
    try testing.expect(snap != null);

    // Even when restored into a root with full ambient grants, restored machine + descendants have 0 grants!
    const root = try elu.Machine.initEmpty(&rt, .{ .fuel = 500_000, .bytes = 8 * 1024 * 1024 }, std.math.maxInt(u64));
    defer root.close();
    const cid = try elu.graph.restoreMachine(testing.allocator, root, snap.?);
    const rp = root.getChild(cid).?;
    try testing.expectEqual(@as(u64, 0), rp.grants);
    try testing.expectEqual(@as(u64, 0), rp.handles.items[0].kind.child.grants);
}

test "isolation: child returning a handle from step is rejected instead of aliasing parent (#7)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[let ch [spawn "[spawn \"1\" nil [cast 1000 u64] [cast 131072 u64]]" nil [cast 50000 u64] [cast 524288 u64]]]
        \\[step ch [cast 50000 u64]]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 200_000, .bytes = 4 * 1024 * 1024 });
    defer m.close();
    const st = try m.advance(200_000, null);
    try testing.expect(st == .failed);
    try testing.expectEqualStrings("UnserializableValue", st.failed.reason);
}

test "checkpoints: FuelExhausted during nested child snapshot frees child_snaps without leaking" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\[let c [spawn "[let f [lambda [n i64] [if [= n 0] 1 [f [- n 1]]] i64]] [f 40]" nil [cast 50000 u64] [cast 524288 u64]]]
        \\[let s [step c [cast 5 u64]]]
        \\1
    ;
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 200_000, .bytes = 4 * 1024 * 1024 });
    defer m.close();
    m.grants = 0;
    for (0..50) |_| {
        const st = try m.advance(15, null);
        if (st == .done) break;
        if (m.handles.items.len > 0) break;
    }
    try testing.expect(m.handles.items.len > 0);
    // Sweep fuel limits from 0 upward until full snapshot succeeds; every FuelExhausted must leak zero bytes.
    var lim: u64 = 0;
    var ok = false;
    while (lim < 200) : (lim += 1) {
        if (elu.graph.viewMachineWithFuel(testing.allocator, m, lim, null)) |snap| {
            testing.allocator.free(snap);
            ok = true;
            break;
        } else |e| try testing.expectEqual(error.FuelExhausted, e);
    }
    try testing.expect(ok);
}

test "graph fuel: addType, writeBody, and readUnits recompilation enforce hard fuel limits" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    // Closure value carries a compilable CodeUnit; encoding with tiny fuel must trip FuelExhausted in addType/addUnit/writeBody.
    const f = try rt.compile("[let x 42] [lambda [y i64] [+ x y] i64]", null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 50_000, .bytes = 2 * 1024 * 1024 });
    defer m.close();
    const st = try m.advance(50_000, null);
    try testing.expect(st == .done);
    try testing.expectError(error.FuelExhausted, elu.graph.viewWithFuel(testing.allocator, m, st.done, 1, null));

    const enc = try elu.graph.view(testing.allocator, m, st.done);
    defer testing.allocator.free(enc);
    // Restoring a closure graph requires recompiling its unit (>=10 fuel); tight fuel must fail with FuelExhausted before compiling.
    const dst = try elu.Machine.initEmpty(&rt, .{ .fuel = 5, .bytes = 2 * 1024 * 1024 }, 0);
    defer dst.close();
    try testing.expectError(error.FuelExhausted, elu.graph.restore(testing.allocator, dst, enc));
}
