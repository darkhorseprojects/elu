const std = @import("std");
const Op = @import("../reduce.zig").Op;
const X = @This();
pub const abi: std.builtin.CallingConvention = .c;
pub const fixed = false;
buf: std.ArrayList(u8) = .empty,
fn word(x: *X, v: u32) void {
    x.buf.appendSliceAssumeCapacity(&@as([4]u8, @bitCast(v)));
}
pub fn pos(x: *X) u32 {
    return @intCast(x.buf.items.len);
}
pub const ctx = 10;
pub const arg = [_]u8{ 11, 12, 13 };
pub const tag = 14;
pub const result = 10;
pub const rhs = 11;
pub const gp = [_]u8{ 9, 18, 19, 20, 21, 22, 23, 24, 25, 26 };
pub const fp = [_]u8{ 8, 9, 18, 19, 20, 21, 22, 23 };
pub const scratch = [_]u8{ 28, 29 };
pub const quota = 27;
pub fn balance(x: *X, off: u32, store: bool) void {
    x.mem(5, 0, .load, false);
    if (store) x.rr(0x3023 | ((off & 0xfe0) << 20), off & 31, 5, quota) else x.rr(0x3003, quota, 5, off);
}
pub fn budget(x: *X, n: u16) u32 {
    if (n <= 2048) x.rr(0x13, quota, quota, 4096 - @as(u32, n)) else {
        x.imm(5, n);
        x.rr(0x40000033, quota, quota, 5);
    }
    x.rr(0x4063, 12, 0, quota);
    return x.rel(.jump, null);
}
pub fn select(x: *X) void {
    x.rr(0x40000033, 10, 0, 10);
    x.rr(0x4033, 11, 11, 12);
    x.rr(0x7033, 10, 10, 11);
    x.rr(0x4033, 10, 10, 12);
}
pub fn param(x: *X, i: u16) void {
    x.mem(10, 1, .load, false);
    x.rr(0x3003, 10, 10, @as(u32, i) * 8);
}
pub fn invoke(x: *X, off: u8) void {
    x.rr(0x3003, 5, 12, off);
    x.rr(0x3003, 5, 5, 0);
    x.rr(0x67, 1, 5, 0);
}
pub fn data(x: *X, off: u8) void {
    x.rr(0x3003, 10, 10, off);
}
pub fn fitsImm(op: Op, n: u64) bool {
    return switch (op) {
        .add, .band, .bor, .xor => n < 2048 or n >= 0xfffffffffffff800,
        else => false,
    };
}
fn rr(x: *X, op: u32, d: u32, a: u32, b: u32) void {
    x.word(op | (d << 7) | (a << 15) | (b << 20));
}
pub fn imm(x: *X, r: u8, v: u64) void {
    const low: u32 = @as(u32, @truncate(v)) & 4095;
    if (v < 2048 or v >= 0xfffffffffffff800) return x.rr(0x13, r, 0, low);
    x.imm(r, (v +% 2048) >> 12);
    x.rr(0x1013, r, r, 12);
    if (low != 0) x.rr(0x13, r, r, low);
}
pub fn enter(x: *X, n: u32) void {
    x.word(0xff010113);
    x.word(0x00113423);
    x.imm(5, n);
    x.rr(0x40000033, 2, 2, 5);
}
pub fn leave(x: *X, n: u32) void {
    x.imm(5, n);
    x.rr(0x33, 2, 2, 5);
    x.word(0x00813083);
    x.word(0x01010113);
    x.word(0x00008067);
}
pub fn mem(x: *X, r: u8, id: u16, mode: enum { load, store, addr }, float: bool) void {
    var off = @as(u32, id) * 8;
    var base: u32 = 2;
    if (off >= 2048) {
        x.imm(6, off);
        x.rr(0x33, 6, 2, 6);
        base = 6;
        off = 0;
    }
    switch (mode) {
        .load => x.rr(if (float) 0x3007 else 0x3003, r, base, off),
        .addr => x.rr(0x13, r, base, off),
        .store => x.rr((if (float) @as(u32, 0x3027) else 0x3023) | ((off & 0xfe0) << 20), off & 31, base, r),
    }
}
pub fn move(x: *X, d: u8, s: u8, float: bool) void {
    if (d != s) x.rr(if (float) 0x22000053 else 0x13, d, s, if (float) s else 0);
}
pub fn convert(x: *X) void {
    x.rr(0xd2000053, 10, 10, 2);
}
pub fn binary(x: *X, op: Op, float: bool, fused: bool, immediate: ?u64) void {
    if (fused and immediate == null) return;
    if (float) {
        const reverse = op == .gt or op == .ge;
        x.rr(switch (op) {
            .add => 0x02000053,
            .sub => 0x0a000053,
            .mul => 0x12000053,
            .div => 0x1a000053,
            .eq, .ne => 0xa2002053,
            .lt, .gt => 0xa2001053,
            .le, .ge => 0xa2000053,
            else => unreachable,
        }, 10, if (reverse) 11 else 10, if (reverse) 10 else 11);
        if (op == .ne) x.rr(0x4013, 10, 10, 1);
        return;
    }
    const code: u32 = switch (op) {
        .add => 0x33,
        .sub => 0x40000033,
        .mul => 0x02000033,
        .div => 0x02004033,
        .rem => 0x02006033,
        .shl => 0x1033,
        .shr => 0x5033,
        .band => 0x7033,
        .bor => 0x6033,
        .xor, .eq, .ne => 0x4033,
        .lt, .le, .gt, .ge => 0x2033,
        else => unreachable,
    };
    if (immediate) |v| return x.rr(code ^ 0x20, 10, 10, @truncate(v));
    const reverse = op == .gt or op == .le;
    x.rr(code, 10, if (reverse) 11 else 10, if (reverse) 10 else 11);
    switch (op) {
        .eq => x.rr(0x3013, 10, 10, 1),
        .ne => x.rr(0x3033, 10, 0, 10),
        .le, .ge => x.rr(0x4013, 10, 10, 1),
        else => {},
    }
}
pub fn stub(x: *X, addr: usize) void {
    x.imm(5, addr);
    x.rr(0x67, 0, 5, 0);
}
pub fn rel(x: *X, kind: enum { call, jump, branch }, op: ?Op) u32 {
    if (kind == .branch) {
        if (op) |cmp| {
            const reverse = cmp == .gt or cmp == .le;
            x.rr(switch (cmp) {
                .eq => 0x63,
                .ne => 0x1063,
                .lt, .gt => 0x4063,
                else => 0x5063,
            }, 12, if (reverse) 11 else 10, if (reverse) 10 else 11);
        } else x.rr(0x1063, 12, 10, 0);
    }
    x.word(0x297);
    x.rr(0x67, @intFromBool(kind == .call), 5, 0);
    return x.pos() - 8;
}
pub fn access(x: *X, byte: bool, store: bool) void {
    if (!byte) x.rr(0x1013, 11, 11, 3);
    x.rr(0x33, 10, 10, 11);
    if (store) x.rr(if (byte) 0x23 else 0x3023, 0, 10, 12) else x.rr(if (byte) 0x4003 else 0x3003, 10, 10, 0);
}
pub fn patch(x: *X, at: u32, dest: u32) void {
    const delta = dest -% at;
    const p = x.buf.items[at..];
    std.mem.writeInt(u32, p[0..4], ((delta +% 2048) & 0xfffff000) | 0x297, .little);
    std.mem.writeInt(u32, p[4..8], std.mem.readInt(u32, p[4..8], .little) | (delta << 20), .little);
}
pub fn initial(stack: []usize, entry: usize) usize {
    const frame = stack[stack.len - 26 ..];
    @memset(frame, 0);
    frame[24] = entry;
    return @intFromPtr(frame.ptr);
}
pub const swap: *const fn (*usize, usize, *anyopaque) callconv(abi) void = @ptrCast(&elu_switch_stack);
fn elu_switch_stack() callconv(.naked) void {
    asm volatile (
        \\ addi sp,sp,-208
        \\ sd s0,0(sp)
        \\ sd s1,8(sp)
        \\ sd s2,16(sp)
        \\ sd s3,24(sp)
        \\ sd s4,32(sp)
        \\ sd s5,40(sp)
        \\ sd s6,48(sp)
        \\ sd s7,56(sp)
        \\ sd s8,64(sp)
        \\ sd s9,72(sp)
        \\ sd s10,80(sp)
        \\ sd s11,88(sp)
        \\ fsd fs0,96(sp)
        \\ fsd fs1,104(sp)
        \\ fsd fs2,112(sp)
        \\ fsd fs3,120(sp)
        \\ fsd fs4,128(sp)
        \\ fsd fs5,136(sp)
        \\ fsd fs6,144(sp)
        \\ fsd fs7,152(sp)
        \\ fsd fs8,160(sp)
        \\ fsd fs9,168(sp)
        \\ fsd fs10,176(sp)
        \\ fsd fs11,184(sp)
        \\ sd ra,192(sp)
        \\ frcsr t0
        \\ sd t0,200(sp)
        \\ sd sp,0(a0)
        \\ mv sp,a1
        \\ mv a0,a2
        \\ ld s0,0(sp)
        \\ ld s1,8(sp)
        \\ ld s2,16(sp)
        \\ ld s3,24(sp)
        \\ ld s4,32(sp)
        \\ ld s5,40(sp)
        \\ ld s6,48(sp)
        \\ ld s7,56(sp)
        \\ ld s8,64(sp)
        \\ ld s9,72(sp)
        \\ ld s10,80(sp)
        \\ ld s11,88(sp)
        \\ fld fs0,96(sp)
        \\ fld fs1,104(sp)
        \\ fld fs2,112(sp)
        \\ fld fs3,120(sp)
        \\ fld fs4,128(sp)
        \\ fld fs5,136(sp)
        \\ fld fs6,144(sp)
        \\ fld fs7,152(sp)
        \\ fld fs8,160(sp)
        \\ fld fs9,168(sp)
        \\ fld fs10,176(sp)
        \\ fld fs11,184(sp)
        \\ ld ra,192(sp)
        \\ ld t0,200(sp)
        \\ fscsr t0
        \\ addi sp,sp,208
        \\ ret
    );
}
