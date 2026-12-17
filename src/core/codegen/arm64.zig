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
pub const ctx = 0;
pub const arg = [_]u8{ 1, 2, 3 };
pub const tag = 4;
pub const result = 0;
pub const rhs = 1;
pub const gp = [_]u8{ 19, 20, 21, 22, 23, 24, 25, 26, 27 };
pub const fp = [_]u8{ 8, 9, 10, 11, 12, 13, 14, 15 };
pub const scratch = [_]u8{ 9, 10 };
pub const quota = 28;
pub fn balance(x: *X, off: u32, store: bool) void {
    x.mem(16, 0, .load, false);
    x.word((if (store) @as(u32, 0xf900021c) else 0xf940021c) | ((off / 8) << 10));
}
pub fn budget(x: *X, n: u16) u32 {
    if (n < 4096) x.word(0xf100039c | (@as(u32, n) << 10)) else {
        x.imm(16, n);
        x.word(0xeb10039c);
    }
    x.word(0x5400004c);
    return x.rel(.jump, null);
}
pub fn select(x: *X) void {
    x.word(0xf100001f);
    x.word(0x9a821020);
}
pub fn param(x: *X, i: u16) void {
    x.mem(0, 1, .load, false);
    x.word(0xf9400000 | (@as(u32, i) << 10));
}
pub fn invoke(x: *X, off: u8) void {
    x.word(0xf9400050 | (@as(u32, off / 8) << 10));
    x.word(0xf9400210);
    x.word(0xd63f0200);
}
pub fn data(x: *X, off: u8) void {
    x.word(0xf9400000 | (@as(u32, off / 8) << 10));
}
pub fn fitsImm(op: Op, n: u64) bool {
    return (op == .add or op == .sub) and n < 4096;
}
pub fn imm(x: *X, r: u8, v: u64) void {
    for (0..4) |k| {
        const part: u32 = @intCast((v >> @intCast(k * 16)) & 0xffff);
        if (k == 0 or part != 0) x.word((if (k == 0) @as(u32, 0xd2800000) else 0xf2800000) | (@as(u32, @intCast(k)) << 21) | (part << 5) | r);
    }
}
pub fn enter(x: *X, n: u32) void {
    x.word(0xa9bf7bfd);
    x.imm(16, n);
    x.word(0xcb3063ff);
}
pub fn leave(x: *X, n: u32) void {
    x.imm(16, n);
    x.word(0x8b3063ff);
    x.word(0xa8c17bfd);
    x.word(0xd65f03c0);
}
pub fn mem(x: *X, r: u8, id: u16, mode: enum { load, store, addr }, float: bool) void {
    if (mode == .addr) {
        x.imm(16, @as(u32, id) * 8);
        return x.word(0x8b3063e0 | @as(u32, r));
    }
    const base: u32 = if (float) 0xfd0003e0 else 0xf90003e0;
    x.word(base | (@as(u32, @intFromBool(mode == .load)) << 22) | (@as(u32, id) << 10) | r);
}
pub fn move(x: *X, d: u8, s: u8, float: bool) void {
    if (d != s) x.word(if (float) 0x1e604000 | (@as(u32, s) << 5) | d else 0xaa0003e0 | (@as(u32, s) << 16) | d);
}
pub fn convert(x: *X) void {
    x.word(0x9e620000);
}
fn cc(op: Op, float: bool) u32 {
    return switch (op) {
        .eq => 0,
        .ne => 1,
        .lt => if (float) 4 else 11,
        .le => if (float) 9 else 13,
        .gt => 12,
        .ge => 10,
        else => unreachable,
    };
}
pub fn binary(x: *X, op: Op, float: bool, fused: bool, immediate: ?u64) void {
    if (immediate) |v| return x.word((if (op == .add) @as(u32, 0x91000000) else 0xd1000000) | (@as(u32, @intCast(v)) << 10));
    if (@backingInt(op) >= @backingInt(Op.lt)) {
        x.word(if (float) 0x1e612000 else 0xeb01001f);
        if (!fused) x.word(0x9a9f07e0 | ((cc(op, float) ^ 1) << 12));
        return;
    }
    x.word(if (float) switch (op) {
        .add => 0x1e612800,
        .sub => 0x1e613800,
        .mul => 0x1e610800,
        .div => 0x1e611800,
        else => unreachable,
    } else switch (op) {
        .add => 0x8b010000,
        .sub => 0xcb010000,
        .mul => 0x9b017c00,
        .div => 0x9ac10c00,
        .rem => rem: {
            x.word(0x9ac10c03);
            break :rem 0x9b018060;
        },
        .band => 0x8a010000,
        .bor => 0xaa010000,
        .xor => 0xca010000,
        .shl => 0x9ac12000,
        .shr => 0x9ac12400,
        else => unreachable,
    });
}
pub fn stub(x: *X, addr: usize) void {
    x.imm(16, addr);
    x.word(0xd61f0200);
}
pub fn rel(x: *X, kind: enum { call, jump, branch }, op: ?Op) u32 {
    if (kind == .branch) x.word(if (op) |cmp| 0x54000040 | cc(cmp, false) else 0xb5000040);
    x.word(if (kind == .call) 0x94000000 else 0x14000000);
    return x.pos() - 4;
}
pub fn access(x: *X, byte: bool, store: bool) void {
    x.word(if (byte) (if (store) @as(u32, 0x38216802) else 0x38616800) else if (store) @as(u32, 0xf8217802) else 0xf8617800);
}
pub fn patch(x: *X, at: u32, dest: u32) void {
    const p = x.buf.items[at..][0..4];
    std.mem.writeInt(u32, p, std.mem.readInt(u32, p, .little) | (((dest -% at) >> 2) & 0x03ffffff), .little);
}
pub fn initial(stack: []usize, entry: usize) usize {
    const frame = stack[stack.len - 22 ..];
    @memset(frame, 0);
    frame[11] = entry;
    frame[20] = 1 << 25;
    return @intFromPtr(frame.ptr);
}
pub const swap: *const fn (*usize, usize, *anyopaque) callconv(abi) void = @ptrCast(&elu_switch_stack);
fn elu_switch_stack() callconv(.naked) void {
    asm volatile (
        \\ sub sp, sp, #176
        \\ stp x19,x20,[sp]
        \\ stp x21,x22,[sp,#16]
        \\ stp x23,x24,[sp,#32]
        \\ stp x25,x26,[sp,#48]
        \\ stp x27,x28,[sp,#64]
        \\ stp x29,x30,[sp,#80]
        \\ stp d8,d9,[sp,#96]
        \\ stp d10,d11,[sp,#112]
        \\ stp d12,d13,[sp,#128]
        \\ stp d14,d15,[sp,#144]
        \\ mrs x3,fpcr
        \\ mrs x4,fpsr
        \\ stp x3,x4,[sp,#160]
        \\ mov x3,sp
        \\ str x3,[x0]
        \\ mov sp,x1
        \\ mov x0,x2
        \\ ldp x19,x20,[sp]
        \\ ldp x21,x22,[sp,#16]
        \\ ldp x23,x24,[sp,#32]
        \\ ldp x25,x26,[sp,#48]
        \\ ldp x27,x28,[sp,#64]
        \\ ldp x29,x30,[sp,#80]
        \\ ldp d8,d9,[sp,#96]
        \\ ldp d10,d11,[sp,#112]
        \\ ldp d12,d13,[sp,#128]
        \\ ldp d14,d15,[sp,#144]
        \\ ldp x3,x4,[sp,#160]
        \\ msr fpcr,x3
        \\ msr fpsr,x4
        \\ add sp, sp, #176
        \\ ret
    );
}
