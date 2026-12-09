const std = @import("std");
const h = @import("harness.zig");
const elu = h.elu;
const ty = h.ty;
const testing = h.testing;

test "gc: stress compaction preserves live graphs and strings" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[let loop [lambda [n i64 acc text]
        \\  [cond [[= n 0] acc]
        \\    [else [let tmp [vec [cast 32 u64] n i64]] [loop [- n 1] acc]]] text]]
        \\[loop 200 "survivor"]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    m.stress_gc = true;
    const st = try h.host.runMachine(m, 10_000_000);
    try testing.expect(st == .done and st.done.ty == ty.TEXT);
    try testing.expectEqualStrings("survivor", try elu.Runtime.borrowBytes(m, st.done));
    try testing.expect(m.arena.gc_count >= 200);
}

test "gc: host callback arguments stay rooted across GC and tail calls" {
    const allocHost = struct {
        fn call(_: *anyopaque, m: *elu.Machine, args: []const elu.Value) !elu.Value {
            _ = try m.allocBytes(ty.TEXT, "garbage-to-force-move");
            try m.collect();
            const s = try elu.Runtime.borrowBytes(m, args[0]);
            var buf: [64]u8 = undefined;
            const out = try std.fmt.bufPrint(&buf, "ok:{s}", .{s});
            return .{ .ty = ty.TEXT, .bits = try m.allocBytes(ty.TEXT, out) };
        }
    }.call;

    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var dummy: u8 = 0;
    const sig = try rt.types.intern(.fn_type, &.{.{ .ty = ty.TEXT }}, ty.TEXT);
    _ = try rt.registerAuthority("test/alloc-echo", sig, allocHost, @ptrCast(&dummy), false);

    const f = try rt.compile(
        \\[let echo [import :host :test/alloc-echo]]
        \\[let s [cast [vec [cast 4 u64] [cast 65 u8] u8] text]]
        \\[echo s]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const st = try h.host.runMachine(m, 10_000_000);
    try testing.expect(st == .done and st.done.ty == ty.TEXT);
    try testing.expectEqualStrings("ok:AAAA", try elu.Runtime.borrowBytes(m, st.done));
}

test "gc: stress GC during closure restore keeps CodeUnit alive (#1) and sweeps unreachable units" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[let g [view [lambda [x i64] [+ x 1] i64]]]
        \\[let loop [lambda [n i64 acc i64]
        \\  [cond [[= n 0] acc]
        \\    [else [let fn2 [restore g [fn [i64] i64]]] [loop [- n 1] [fn2 acc]]]] i64]]
        \\[loop 8 0]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    m.stress_gc = true;
    const st = try h.host.runMachine(m, 10_000_000);
    try testing.expect(st == .done and @as(i64, @bitCast(st.done.bits)) == 8);
    try m.collect();
    try testing.expectEqual(@as(usize, 1), m.owned_units.items.len);
}

test "lifetime: cross-runtime Fn rejected cleanly (#15)" {
    var rt1 = try elu.Runtime.init(testing.allocator);
    defer rt1.deinit();
    var rt2 = try elu.Runtime.init(testing.allocator);
    defer rt2.deinit();
    const f1 = try rt1.compile("42", null, &.{});
    defer f1.unit.release();
    try testing.expectError(error.InvalidReference, rt2.create(f1, &.{}, .{}));
}

test "gc: collect decommits trailing pages and frees budget for child spawn" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[let _ [vec [cast 32768 u64] 1 i64]]
        \\42
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 10_000_000, .bytes = 512 * 1024 });
    defer m.close();
    const st = try m.advance(10_000_000, null);
    try testing.expect(st == .done);
    const before = m.arena.committed;
    try testing.expect(before >= 256 * 1024);
    try m.collect();
    try testing.expect(m.arena.committed < before);
    try testing.expect(m.memUsed() < 128 * 1024);
}

test "compile: bounded CodeUnit rejects child spawn exceeding byte cap" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(
        \\[spawn "42" nil [cast 10000 u64] [cast 64 u64]]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 10_000_000, .bytes = 1024 * 1024 });
    defer m.close();
    const st = try m.advance(10_000_000, null);
    try testing.expect(st == .failed);
    try testing.expectEqualStrings("MemoryExhausted", st.failed.reason);
}
