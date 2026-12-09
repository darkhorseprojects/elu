const std = @import("std");
pub const elu = @import("elu");
pub const host = @import("host");
pub const ty = elu.ty;
pub const testing = std.testing;

pub fn eval(src: []const u8) !elu.Value {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const st = try host.runMachine(m, 10_000_000);
    if (st != .done) return error.TestUnexpectedResult;
    return st.done;
}

pub fn evalFail(src: []const u8) ![]const u8 {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const st = try host.runMachine(m, 10_000_000);
    if (st != .failed) return error.TestUnexpectedResult;
    return st.failed.reason;
}

pub fn evalI64(src: []const u8) !i64 {
    const v = try eval(src);
    try testing.expectEqual(ty.I64, v.ty);
    return @bitCast(v.bits);
}

pub fn evalBool(src: []const u8) !bool {
    const v = try eval(src);
    try testing.expectEqual(ty.BOOL, v.ty);
    return v.bits != 0;
}

pub fn evalText(src: []const u8, out: []u8) ![]const u8 {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const st = try host.runMachine(m, 10_000_000);
    if (st != .done or st.done.ty != ty.TEXT) return error.TestUnexpectedResult;
    const bs = try elu.Runtime.borrowBytes(m, st.done);
    @memcpy(out[0..bs.len], bs);
    return out[0..bs.len];
}
