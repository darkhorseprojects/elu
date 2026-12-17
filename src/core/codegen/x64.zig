const std = @import("std");
const Op = @import("../reduce.zig").Op;
const X = @This();
pub const fixed = true;
pub const ctx = 7;
pub const arg = [_]u8{ 6, 2, 1 };
pub const tag = 8;
pub const result = 0;
pub const rhs = 1;
pub const gp = [_]u8{ 3, 5, 12, 13, 14 };
pub const fp = [_]u8{ 2, 3, 4, 5, 6, 7 };
pub const scratch = [_]u8{ 9, 10 };
pub const quota = 15;
pub fn balance(x: *X, off: u32, store: bool) void {
    x.mem(11, 0, .load, false);
    x.bytes(&.{ 0x4d, if (store) 0x89 else 0x8b, 0xbb });
    x.word(off);
}
pub fn budget(x: *X, n: u16) u32 {
    x.bytes(&.{ 0x49, 0x81, 0xef });
    x.word(n);
    x.bytes(&.{ 0x0f, 0x8e });
    x.word(0);
    return x.pos() - 4;
}
pub fn select(x: *X) void {
    x.bytes(&.{ 0x48, 0x85, 0xc0, 0x48, 0x89, 0xd0, 0x48, 0x0f, 0x45, 0xc1 });
}
pub fn param(x: *X, i: u16) void {
    x.mem(0, 1, .load, false);
    x.bytes(&.{ 0x48, 0x8b, 0x40, @intCast(i * 8) });
}
pub fn invoke(x: *X, off: u8) void {
    x.bytes(&.{ 0x48, 0x8b, 0x42, off, 0xff, 0x10 });
}
pub fn data(x: *X, off: u8) void {
    x.bytes(&.{ 0x48, 0x8b, 0x40, off });
}
pub const abi: std.builtin.CallingConvention = .{ .x86_64_sysv = .{} };
buf: std.ArrayList(u8) = .empty,
pub fn fitsImm(op: Op, n: u64) bool {
    return switch (op) {
        .add, .sub, .band, .bor, .xor => n <= 0x7fffffff or n >= 0xffffffff80000000,
        else => false,
    };
}
fn bytes(x: *X, b: []const u8) void {
    x.buf.appendSliceAssumeCapacity(b);
}
fn word(x: *X, v: u32) void {
    x.bytes(&@as([4]u8, @bitCast(v)));
}
pub fn pos(x: *X) u32 {
    return @intCast(x.buf.items.len);
}
pub fn enter(x: *X, size: u32) void {
    x.bytes(&.{ 0x48, 0x81, 0xec });
    x.word(size + 8);
}
pub fn leave(x: *X, size: u32) void {
    x.bytes(&.{ 0x48, 0x81, 0xc4 });
    x.word(size + 8);
    x.bytes(&.{0xc3});
}
pub fn imm(x: *X, r: u8, v: u64) void {
    if (r >= 8 or v > 0xffffffff) x.bytes(&.{0x40 | (r >> 3) | (if (v > 0xffffffff) @as(u8, 8) else 0)});
    if (v == 0 and r < 8) return x.bytes(&.{ 0x31, 0xc0 + 9 * r });
    x.bytes(&.{0xb8 + (r & 7)});
    x.word(@truncate(v));
    if (v > 0xffffffff) x.word(@truncate(v >> 32));
}
pub fn mem(x: *X, r: u8, id: u16, mode: enum { load, store, addr }, float: bool) void {
    const off = @as(u32, id) * 8;
    if (float) x.bytes(&.{0xf2});
    if (!float or r >= 8) x.bytes(&.{(if (float) @as(u8, 0x40) else 0x48) | (r >> 3) << 2});
    if (float) x.bytes(&.{0x0f});
    const op: u8 = if (float) (if (mode == .load) @as(u8, 0x10) else 0x11) else switch (mode) {
        .load => 0x8b,
        .store => 0x89,
        .addr => 0x8d,
    };
    x.bytes(&.{ op, (if (off < 128) @as(u8, 0x44) else 0x84) + (r & 7) * 8, 0x24 });
    if (off < 128) x.bytes(&.{@intCast(off)}) else x.word(off);
}
pub fn move(x: *X, d: u8, s: u8, float: bool) void {
    if (d == s) return;
    const rex: u8 = 0x40 | ((d >> 3) << 2) | (s >> 3);
    if (float) {
        if (rex != 0x40) x.bytes(&.{rex});
        x.bytes(&.{ 0x0f, 0x28 });
    } else x.bytes(&.{ rex | 8, 0x8b });
    x.bytes(&.{0xc0 + (d & 7) * 8 + (s & 7)});
}
pub fn convert(x: *X) void {
    x.bytes(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0 });
}
fn cc(op: Op) u8 {
    return switch (op) {
        .eq => 4,
        .ne => 5,
        .lt => 12,
        .le => 14,
        .gt => 15,
        .ge => 13,
        else => unreachable,
    };
}
fn extension(op: Op) u8 {
    return switch (op) {
        .add => 0,
        .sub => 5,
        .band => 4,
        .bor => 1,
        .xor => 6,
        else => unreachable,
    };
}
pub fn binary(x: *X, op: Op, float: bool, fused: bool, immediate: ?u64) void {
    if (float) {
        if (@backingInt(op) >= @backingInt(Op.lt)) {
            const reverse = op == .lt or op == .le;
            x.bytes(&.{ 0x66, 0x0f, 0x2e, if (reverse) 0xc8 else 0xc1 });
            x.bytes(&.{ 0x0f, switch (op) {
                .eq => 0x94,
                .ne => 0x95,
                .lt, .gt => 0x97,
                else => 0x93,
            }, 0xc0 });
            if (op == .eq or op == .ne) x.bytes(&.{ 0x0f, if (op == .eq) 0x9b else 0x9a, 0xc1, if (op == .eq) 0x20 else 0x08, 0xc8 });
            return x.bytes(&.{ 0x0f, 0xb6, 0xc0 });
        }
        x.bytes(&.{ 0xf2, 0x0f, switch (op) {
            .add => 0x58,
            .sub => 0x5c,
            .mul => 0x59,
            .div => 0x5e,
            else => unreachable,
        }, 0xc1 });
        x.bytes(&.{ 0x66, 0x0f, 0x2e, 0xc0, 0x7b, 15 });
        x.imm(0, 0x7ff8000000000000);
        return x.bytes(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc0 });
    }
    if (immediate) |v| {
        x.bytes(&.{ 0x48, 0x81, 0xc0 + extension(op) * 8 });
        return x.word(@truncate(v));
    }
    switch (op) {
        .add, .sub, .band, .bor, .xor => x.bytes(&.{ 0x48, extension(op) * 8 + 1, 0xc8 }),
        .mul => x.bytes(&.{ 0x48, 0x0f, 0xaf, 0xc1 }),
        .div, .rem => {
            x.bytes(&.{ 0x48, 0x99, 0x48, 0xf7, 0xf9 });
            if (op == .rem) x.move(0, 2, false);
        },
        .shl, .shr => x.bytes(&.{ 0x48, 0xd3, if (op == .shl) 0xe0 else 0xe8 }),
        else => {
            x.bytes(&.{ 0x48, 0x39, 0xc8 });
            if (!fused) x.bytes(&.{ 0x0f, 0x90 + cc(op), 0xc0, 0x0f, 0xb6, 0xc0 });
        },
    }
}
pub fn stub(x: *X, addr: usize) void {
    x.imm(0, addr);
    x.bytes(&.{ 0xff, 0xe0 });
}
pub fn rel(x: *X, kind: enum { call, jump, branch }, op: ?Op) u32 {
    switch (kind) {
        .call => x.bytes(&.{0xe8}),
        .jump => x.bytes(&.{0xe9}),
        .branch => {
            if (op == null) x.bytes(&.{ 0x48, 0x85, 0xc0 });
            x.bytes(&.{ 0x0f, if (op) |cmp| 0x80 + (cc(cmp) ^ 1) else 0x84 });
        },
    }
    x.word(0);
    return x.pos() - 4;
}
pub fn access(x: *X, byte: bool, store: bool) void {
    if (byte) {
        if (store) x.bytes(&.{ 0x88, 0x14, 0x08 }) else x.bytes(&.{ 0x0f, 0xb6, 0x04, 0x08 });
    } else if (store) x.bytes(&.{ 0x48, 0x89, 0x14, 0xc8 }) else x.bytes(&.{ 0x48, 0x8b, 0x04, 0xc8 });
}
pub fn patch(x: *X, at: u32, dest: u32) void {
    std.mem.writeInt(u32, x.buf.items[at..][0..4], dest -% at -% 4, .little);
}

pub fn initial(stack: []usize, entry: usize) usize {
    const frame = stack[stack.len - 9 ..];
    @memset(frame, 0);
    frame[0] = 0x037f00001f80;
    frame[7] = entry;
    return @intFromPtr(frame.ptr);
}
pub const swap: *const fn (*usize, usize, *anyopaque) callconv(abi) void = @ptrCast(&elu_switch_stack);
fn elu_switch_stack() callconv(.naked) void {
    asm volatile (
        \\ pushq %%rbp
        \\ pushq %%rbx
        \\ pushq %%r12
        \\ pushq %%r13
        \\ pushq %%r14
        \\ pushq %%r15
        \\ subq $8, %%rsp
        \\ stmxcsr (%%rsp)
        \\ fnstcw 4(%%rsp)
        \\ movq %%rsp, (%%rdi)
        \\ movq %%rsi, %%rsp
        \\ movq %%rdx, %%rdi
        \\ ldmxcsr (%%rsp)
        \\ fldcw 4(%%rsp)
        \\ addq $8, %%rsp
        \\ popq %%r15
        \\ popq %%r14
        \\ popq %%r13
        \\ popq %%r12
        \\ popq %%rbx
        \\ popq %%rbp
        \\ retq
    );
}
