const std = @import("std");
const builtin = @import("builtin");
const em = @import("../emit.zig");

const is_win = builtin.os.tag == .windows;
const gpr_map = if (is_win) [_]u4{ 8, 9, 10, 1, 3, 15 } else [_]u4{ 8, 9, 10, 1, 3, 15, 6, 7 };
pub const gpr_count: usize = gpr_map.len;
pub const fp_count: usize = 12;

fn gpr(id: u8) u4 {
    return if (id == em.TMP0) 0 else if (id == em.TMP1) 11 else gpr_map[id];
}
fn xmm(id: u8) u4 {
    return if (id == em.TMP0) 14 else if (id == em.TMP1) 15 else @intCast(id);
}
const cc_tbl = [_]u8{ 0x84, 0x85, 0x8c, 0x8d, 0x8e, 0x8f, 0x82, 0x83, 0x86, 0x87 };
const alu_rr = [_]u8{ 0x01, 0x29, 0, 0, 0x21, 0x09, 0x31 };
const alu_ri = [_]u3{ 0, 5, 0, 0, 4, 1, 6 };
const fp_op = [_]u8{ 0x58, 0x5c, 0x59, 0x5e, 0, 0, 0 };

pub const Emitter = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator) Emitter {
        return .{ .gpa = gpa };
    }
    pub fn deinit(self: *Emitter) void {
        self.buf.deinit(self.gpa);
    }
    pub fn pos(self: *const Emitter) usize {
        return self.buf.items.len;
    }
    fn emit(self: *Emitter, b: []const u8) !void {
        @call(.never_inline, std.ArrayList(u8).appendSlice, .{ &self.buf, self.gpa, b }) catch return error.OutOfMemory;
    }
    fn rex(w: bool, r: u4, b: u4) u8 {
        return 0x40 | (@as(u8, @intFromBool(w)) << 3) | (@as(u8, r >> 3) << 2) | (b >> 3);
    }
    fn modrm(m: u2, r: u4, rm: u4) u8 {
        return (@as(u8, m) << 6) | (@as(u8, r & 7) << 3) | (rm & 7);
    }
    fn movRaw(self: *Emitter, d: u4, s: u4) !void {
        if (d != s) try self.emit(&.{ rex(true, s, d), 0x89, modrm(3, s, d) });
    }
    fn immRaw(self: *Emitter, d: u4, v: u64) !void {
        if (v == 0) return if (d >= 8) self.emit(&.{ 0x45, 0x31, modrm(3, d, d) }) else self.emit(&.{ 0x31, modrm(3, d, d) });
        var b: [10]u8 = .{ rex(true, 0, d), 0xb8 | @as(u8, d & 7), 0, 0, 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u64, b[2..10], v, .little);
        try self.emit(&b);
    }
    fn memOp(self: *Emitter, w: bool, op: u8, r: u4, base: u4, disp: i32) !void {
        var b: [10]u8 = undefined;
        var n: usize = 0;
        const rx = rex(w, r, base);
        if (rx != 0x40) {
            b[n] = rx;
            n += 1;
        }
        b[n] = op;
        n += 1;
        const m: u2 = if (disp == 0 and (base & 7) != 5) 0 else if (disp >= -128 and disp <= 127) 1 else 2;
        b[n] = modrm(m, r, base);
        n += 1;
        if ((base & 7) == 4) {
            b[n] = 0x24;
            n += 1;
        }
        if (m == 1) {
            b[n] = @bitCast(@as(i8, @intCast(disp)));
            n += 1;
        } else if (m == 2) {
            std.mem.writeInt(i32, b[n..][0..4], disp, .little);
            n += 4;
        }
        try self.emit(b[0..n]);
    }
    fn aluRaw(self: *Emitter, op: u8, d: u4, s: u4) !void {
        try self.emit(&.{ rex(true, s, d), op, modrm(3, s, d) });
    }
    fn aluImmRaw(self: *Emitter, ext: u3, d: u4, v: i32) !void {
        if (v >= -128 and v <= 127) return self.emit(&.{ rex(true, 0, d), 0x83, modrm(3, ext, d), @bitCast(@as(i8, @intCast(v))) });
        var b: [7]u8 = .{ rex(true, 0, d), 0x81, modrm(3, ext, d), 0, 0, 0, 0 };
        std.mem.writeInt(i32, b[3..7], v, .little);
        try self.emit(&b);
    }
    fn xmmOp(self: *Emitter, pfx: u8, op: u8, a: u4, b: u4) !void {
        const rx = rex(false, a, b);
        if (rx != 0x40) try self.emit(&.{ pfx, rx, 0x0f, op, modrm(3, a, b) }) else try self.emit(&.{ pfx, 0x0f, op, modrm(3, a, b) });
    }
    fn movXG(self: *Emitter, to_x: bool, x: u4, r: u4) !void {
        try self.emit(&.{ 0x66, rex(true, x, r), 0x0f, if (to_x) 0x6e else 0x7e, modrm(3, x, r) });
    }

    pub fn prologue(self: *Emitter) !void {
        for ([_]u4{ 3, 12, 13, 14, 15 }) |r| try (if (r >= 8) self.emit(&.{ 0x41, 0x50 | @as(u8, r & 7) }) else self.emit(&.{0x50 | @as(u8, r & 7)}));
        try self.movRaw(13, if (is_win) 1 else 7);
        try self.movRaw(14, if (is_win) 2 else 6);
        try self.memOp(true, 0x8b, 12, 13, 0);
        try self.memOp(true, 0x8b, 0, 13, 16);
        try self.aluRaw(0x85, 0, 0);
        try self.emit(&.{ 0x74, 0x02, 0xff, 0xe0 });
    }
    pub fn epilogue(self: *Emitter) !void {
        for ([_]u4{ 15, 14, 13, 12, 3 }) |r| try (if (r >= 8) self.emit(&.{ 0x41, 0x58 | @as(u8, r & 7) }) else self.emit(&.{0x58 | @as(u8, r & 7)}));
        try self.emit(&.{0xc3});
    }
    fn memSlot(self: *Emitter, store: bool, fp: bool, reg: u8, base_hw: u4, idx: u16) !void {
        const disp: i32 = @intCast(idx * 8);
        if (!fp) return self.memOp(true, if (store) 0x89 else 0x8b, gpr(reg), base_hw, disp);
        if (store) {
            try self.movXG(false, xmm(reg), 0);
            try self.memOp(true, 0x89, 0, base_hw, disp);
        } else {
            try self.memOp(true, 0x8b, 0, base_hw, disp);
            try self.movXG(true, xmm(reg), 0);
        }
    }
    pub fn slotMem(self: *Emitter, store: bool, fp: bool, reg: u8, slot: u16) !void {
        return self.memSlot(store, fp, reg, 14, slot);
    }
    pub fn fieldMem(self: *Emitter, store: bool, fp: bool, reg: u8, base: u8, fi: u16) !void {
        return self.memSlot(store, fp, reg, gpr(base), 2 + fi);
    }
    pub fn mov(self: *Emitter, fp: bool, dst: u8, src: u8) !void {
        if (fp) {
            if (xmm(dst) != xmm(src)) try self.xmmOp(0x66, 0x28, xmm(dst), xmm(src));
        } else try self.movRaw(gpr(dst), gpr(src));
    }
    pub fn movImm(self: *Emitter, fp: bool, dst: u8, val: u64) !void {
        if (!fp) return self.immRaw(gpr(dst), val);
        try self.immRaw(0, val);
        try self.movXG(true, xmm(dst), 0);
    }
    pub fn alu(self: *Emitter, op: em.Op, dst: u8, a: u8, b: u8) !void {
        const dr = gpr(dst);
        var br = gpr(b);
        if (dr == br and dr != gpr(a)) {
            try self.movRaw(11, br);
            br = 11;
        }
        try self.movRaw(dr, gpr(a));
        if (op == .mul) try self.emit(&.{ rex(true, dr, br), 0x0f, 0xaf, modrm(3, dr, br) }) else try self.aluRaw(alu_rr[@backingInt(op)], dr, br);
    }
    pub fn aluImm(self: *Emitter, op: em.Op, dst: u8, a: u8, imm: i32) !void {
        try self.movRaw(gpr(dst), gpr(a));
        try self.aluImmRaw(alu_ri[@backingInt(op)], gpr(dst), imm);
    }
    pub fn narrow(self: *Emitter, dst: u8, bits: u8, signed: bool) !void {
        const dr = gpr(dst);
        const sh: u8 = @intCast(64 - bits);
        try self.emit(&.{ rex(true, 0, dr), 0xc1, modrm(3, 4, dr), sh, rex(true, 0, dr), 0xc1, modrm(3, if (signed) 7 else 5, dr), sh });
    }
    pub fn fpAlu(self: *Emitter, op: em.Op, dst: u8, a: u8, b: u8) !void {
        const dx = xmm(dst);
        var bx = xmm(b);
        if (dx == bx and dx != xmm(a)) {
            try self.xmmOp(0x66, 0x28, 15, bx);
            bx = 15;
        }
        if (dx != xmm(a)) try self.xmmOp(0x66, 0x28, dx, xmm(a));
        try self.xmmOp(0xf2, fp_op[@backingInt(op)], dx, bx);
    }
    pub fn cmp(self: *Emitter, a: u8, b: u8, op: em.Op, uns: bool) !em.Cond {
        try self.aluRaw(0x39, gpr(a), gpr(b));
        return if (op == .eq) .eq else if (op == .lt) (if (uns) .ult else .lt) else (if (uns) .ule else .le);
    }
    pub fn cmpImm(self: *Emitter, a: u8, imm: i32, op: em.Op, uns: bool) !em.Cond {
        try self.aluImmRaw(7, gpr(a), imm);
        return if (op == .eq) .eq else if (op == .lt) (if (uns) .ult else .lt) else (if (uns) .ule else .le);
    }
    pub fn fpCmp(self: *Emitter, a: u8, b: u8, op: em.Op) !em.Cond {
        try self.xmmOp(0x66, 0x2e, xmm(a), xmm(b));
        return ([_]em.Cond{ .eq, .ult, .ule })[@backingInt(op) - @backingInt(em.Op.eq)];
    }
    pub fn cset(self: *Emitter, dst: u8, cc: em.Cond) !void {
        const dr = gpr(dst);
        var b: [8]u8 = undefined;
        var n: usize = 0;
        if (dr >= 4) {
            b[n] = rex(false, 0, dr);
            n += 1;
        }
        b[n..][0..3].* = .{ 0x0f, cc_tbl[@backingInt(cc)] + 0x10, modrm(3, 0, dr) };
        n += 3;
        const rx = rex(false, dr, dr);
        if (rx != 0x40) {
            b[n] = rx;
            n += 1;
        }
        b[n..][0..3].* = .{ 0x0f, 0xb6, modrm(3, dr, dr) };
        try self.emit(b[0 .. n + 3]);
    }
    pub fn len32(self: *Emitter, dst: u8, src: u8) !void {
        try self.memOp(false, 0x8b, gpr(dst), gpr(src), 4);
    }
    pub fn jmp(self: *Emitter) !usize {
        const p = self.pos() + 1;
        try self.emit(&.{ 0xe9, 0, 0, 0, 0 });
        return p;
    }
    pub fn jcc(self: *Emitter, cc: em.Cond) !usize {
        const p = self.pos() + 2;
        try self.emit(&.{ 0x0f, cc_tbl[@backingInt(cc)], 0, 0, 0, 0 });
        return p;
    }
    pub fn jccZero(self: *Emitter, r: u8) !usize {
        try self.aluImmRaw(7, gpr(r), 0);
        return self.jcc(.eq);
    }
    pub fn patch(self: *Emitter, off: usize, target: usize) void {
        std.mem.writeInt(i32, self.buf.items[off..][0..4], @intCast(@as(isize, @intCast(target)) - @as(isize, @intCast(off + 4))), .little);
    }
    pub fn subCredit(self: *Emitter, n: u32) !usize {
        try self.aluImmRaw(5, 12, @intCast(n));
        return self.jcc(.lt);
    }
    pub fn addCredit(self: *Emitter, n: u32) !void {
        try self.aluImmRaw(0, 12, @intCast(n));
    }
    pub fn storeResumeOff(self: *Emitter, off: u32) !void {
        try self.immRaw(11, off);
        try self.memOp(true, 0x89, 11, 13, 24);
    }
    pub fn retOk(self: *Emitter, src: u8, fp: bool) !void {
        if (fp) try self.movXG(false, xmm(src), 0) else try self.movRaw(0, gpr(src));
        try self.memOp(true, 0x89, 12, 13, 0);
        try self.memOp(true, 0x89, 0, 13, 8);
        try self.immRaw(0, 0);
        try self.epilogue();
    }
    pub fn retYield(self: *Emitter, off: u32) !void {
        try self.memOp(true, 0x89, 12, 13, 0);
        try self.storeResumeOff(off);
        try self.immRaw(0, 1);
        try self.epilogue();
    }
    pub fn callRt(self: *Emitter, fn_ptr: usize, a: u64, b: u64, c: u64) !usize {
        try self.memOp(true, 0x89, 12, 13, 0);
        const args = if (is_win) [_]u4{ 1, 2, 8, 9 } else [_]u4{ 7, 6, 2, 1 };
        try self.movRaw(args[0], 13);
        try self.immRaw(args[1], a);
        try self.immRaw(args[2], b);
        try self.immRaw(args[3], c);
        try self.immRaw(0, fn_ptr);
        if (is_win) try self.aluImmRaw(5, 4, 32);
        try self.emit(&.{ 0xff, modrm(3, 2, 0) });
        if (is_win) try self.aluImmRaw(0, 4, 32);
        try self.memOp(true, 0x8b, 12, 13, 0);
        try self.aluImmRaw(7, 0, 0);
        return self.jcc(.ne);
    }
};
