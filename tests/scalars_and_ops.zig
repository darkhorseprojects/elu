const std = @import("std");
const h = @import("harness.zig");
const elu = h.elu;
const ty = h.ty;
const testing = h.testing;

test "scalars: arithmetic, narrow ints, floats, and SIMD vectors" {
    try testing.expectEqual(@as(i64, 42), try h.evalI64("[+ 20 22]"));
    try testing.expectEqual(@as(i64, -7), try h.evalI64("[- 3 10]"));
    try testing.expectEqual(@as(i64, 2), try h.evalI64("[% 17 5]"));
    try testing.expect(try h.evalBool("[= [cast [+ [cast 120 i8] [cast 20 i8]] i64] -116]"));
    try testing.expect(try h.evalBool("[= [cast [shr [cast -8 i8] [cast 1 i8]] i64] -4]"));
    try testing.expect(try h.evalBool("[< 1.5 2.5]"));
    try testing.expectEqual(@as(i64, 30), try h.evalI64(
        \\[let a [vec [cast 4 u64] 10 i64]]
        \\[let b [vec [cast 4 u64] 20 i64]]
        \\[let c [vec [cast 4 u64] 0 i64]]
        \\[+ c a b]
        \\[get c [cast 3 u64]]
    ));
}

test "scalars: bitcast canonicalizes signed narrow integers (issue #10)" {
    // u8 255 -> bits i8 must be canonical sign-extended -1, agreeing across cmp, cast, arithmetic
    try testing.expect(try h.evalBool("[= [bits [cast 255 u8] i8] [cast -1 i8]]"));
    try testing.expect(try h.evalBool("[< [bits [cast 255 u8] i8] [cast 0 i8]]"));
    try testing.expectEqual(@as(i64, -1), try h.evalI64("[cast [bits [cast 255 u8] i8] i64]"));
    try testing.expect(try h.evalBool("[= [bits [cast 65535 u16] i16] [cast -1 i16]]"));
}

test "scalars: validateValue rejects noncanonical scalars (issue #10)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const i8_ty = try rt.types.internInt(true, 8);
    const f = try rt.compile("[lambda [x i8] x i8]", null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    // 255 (0x00ff) is noncanonical for i8 (-1 must be 0xffff_ffff_ffff_ffff)
    try testing.expectError(error.InvalidCast, m.validateValue(.{ .ty = i8_ty, .bits = 255 }, i8_ty));
    try m.validateValue(.{ .ty = i8_ty, .bits = @bitCast(@as(i64, -1)) }, i8_ty);
    // bool with bits=2 is noncanonical
    try testing.expectError(error.InvalidCast, m.validateValue(.{ .ty = ty.BOOL, .bits = 2 }, ty.BOOL));
}

test "text: UTF-8 invariant enforced on literals, casts, and allocBytes (issue #16)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    // Invalid UTF-8 in source literal rejected at compile time
    const bad_lit = [_]u8{ '"', 0xff, 0xfe, '"' };
    try testing.expectError(error.InvalidUtf8, rt.compile(&bad_lit, null, &.{}));
    // Invalid UTF-8 in [vec u8] -> text cast fails at runtime
    const reason = try h.evalFail(
        \\[let v [vec [cast 2 u64] [cast 255 u8] u8]]
        \\[cast v text]
    );
    try testing.expectEqualStrings("InvalidUtf8", reason);
    // allocBytes rejects invalid UTF-8 for ty.TEXT
    const f = try rt.compile("nil", null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    try testing.expectError(error.InvalidUtf8, m.allocBytes(ty.TEXT, &.{ 0xff, 0xfe }));
}
