const std = @import("std");
const em = @import("../emit.zig");

const gpr_map = [_]u5{ 9, 10, 11, 12, 13, 14 };
pub const gpr_count: usize = gpr_map.len;
pub const fp_count: usize = 6;
fn gpr(id: u8) u5 {
    return if (id == em.TMP0) 15 else if (id == em.TMP1) 16 else gpr_map[id];
}
fn fpr(id: u8) u5 {
    return if (id == em.TMP0) 6 else if (id == em.TMP1) 7 else @intCast(id);
}
const cc_tbl = [_]u4{ 0, 1, 11, 10, 13, 12, 3, 2, 9, 8 };
const alu_tbl = [_]u32{ 0x8b000000, 0xcb000000, 0x9b007c00, 0, 0x8a000000, 0xaa000000, 0xca000000 };
const fp_tbl = [_]u32{ 0x1e602800, 0x1e603800, 0x1e600800, 0x1e601800, 0, 0, 0 };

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
    fn insn(self: *Emitter, w: u32) !void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, w, .little);
        @call(.never_inline, std.ArrayList(u8).appendSlice, .{ &self.buf, self.gpa, &b }) catch return error.OutOfMemory;
    }
    fn movRaw(self: *Emitter, rd: u5, rm: u5) !void {
        if (rd != rm) try self.insn(0xaa0003e0 | (@as(u32, rm) << 16) | rd);
    }
    fn fmov(self: *Emitter, to_fp: bool, fr: u5, gr: u5) !void {
        try self.insn(if (to_fp) 0x9e670000 | (@as(u32, gr) << 5) | fr else 0x9e660000 | (@as(u32, fr) << 5) | gr);
    }
    fn immRaw(self: *Emitter, rd: u5, v: u64) !void {
        try self.insn(0xd2800000 | (@as(u32, @as(u16, @truncate(v))) << 5) | rd);
        for (1..4) |k| {
            const p: u16 = @truncate(v >> @intCast(k * 16));
            if (p != 0) try self.insn(0xf2800000 | (@as(u32, @intCast(k)) << 21) | (@as(u32, p) << 5) | rd);
        }
    }
    fn mem64(self: *Emitter, store: bool, rt: u5, rn: u5, off8: u12) !void {
        try self.insn((if (store) @as(u32, 0xf9000000) else 0xf9400000) | (@as(u32, off8) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn prologue(self: *Emitter) !void {
        try self.insn(0xa9bd7bfd);
        try self.insn(0xa90153f3);
        try self.mem64(true, 21, 31, 4);
        try self.movRaw(19, 0);
        try self.movRaw(20, 1);
        try self.mem64(false, 21, 19, 0);
        try self.mem64(false, 15, 19, 2);
        try self.insn(0xb400004f);
        try self.insn(0xd61f01e0);
    }
    pub fn epilogue(self: *Emitter) !void {
        try self.mem64(false, 21, 31, 4);
        try self.insn(0xa94153f3);
        try self.insn(0xa8c37bfd);
        try self.insn(0xd65f03c0);
    }
    pub fn mem(self: *Emitter, store: bool, fp: bool, reg: u8, base: ?u8, idx: u16) !void {
        const bh: u5 = if (base) |b| gpr(b) else 20;
        const raw: u32 = if (base != null) @as(u32, idx) + 2 else idx;
        if (raw > std.math.maxInt(u12)) return error.InvalidForm;
        const off: u12 = @intCast(raw);
        if (!fp) return self.mem64(store, gpr(reg), bh, off);
        if (store) {
            try self.fmov(false, fpr(reg), 15);
            try self.mem64(true, 15, bh, off);
        } else {
            try self.mem64(false, 15, bh, off);
            try self.fmov(true, fpr(reg), 15);
        }
    }
    pub fn mov(self: *Emitter, fp: bool, dst: u8, src: u8) !void {
        if (fp) {
            if (fpr(dst) != fpr(src)) try self.insn(0x1e604000 | (@as(u32, fpr(src)) << 5) | fpr(dst));
        } else try self.movRaw(gpr(dst), gpr(src));
    }
    pub fn movImm(self: *Emitter, fp: bool, dst: u8, val: u64) !void {
        if (!fp) return self.immRaw(gpr(dst), val);
        try self.immRaw(15, val);
        try self.fmov(true, fpr(dst), 15);
    }
    pub fn alu(self: *Emitter, op: em.Op, dst: u8, a: u8, b: u8) !void {
        try self.insn(alu_tbl[@backingInt(op)] | (@as(u32, gpr(b)) << 16) | (@as(u32, gpr(a)) << 5) | gpr(dst));
    }
    pub fn aluImm(self: *Emitter, op: em.Op, dst: u8, a: u8, imm: i32) !void {
        try self.immRaw(16, @bitCast(@as(i64, imm)));
        try self.alu(op, dst, a, em.TMP1);
    }
    pub fn narrow(self: *Emitter, dst: u8, bits: u8, signed: bool) !void {
        const r = gpr(dst);
        const sh: u6 = @intCast(64 - bits);
        try self.insn(0xd3400000 | (@as(u32, @intCast((64 - @as(u7, sh)) & 63)) << 16) | (@as(u32, @intCast(63 - sh)) << 10) | (@as(u32, r) << 5) | r);
        try self.insn((if (signed) @as(u32, 0x9340fc00) else 0xd340fc00) | (@as(u32, sh) << 16) | (@as(u32, r) << 5) | r);
    }
    pub fn fpAlu(self: *Emitter, op: em.Op, dst: u8, a: u8, b: u8) !void {
        try self.insn(fp_tbl[@backingInt(op)] | (@as(u32, fpr(b)) << 16) | (@as(u32, fpr(a)) << 5) | fpr(dst));
    }
    pub fn cmp(self: *Emitter, a: u8, b: u8, op: em.Op, uns: bool) !em.Cond {
        try self.insn(0xeb00001f | (@as(u32, gpr(b)) << 16) | (@as(u32, gpr(a)) << 5));
        return op.toCond(uns);
    }
    pub fn cmpImm(self: *Emitter, a: u8, imm: i32, op: em.Op, uns: bool) !em.Cond {
        try self.immRaw(16, @bitCast(@as(i64, imm)));
        return self.cmp(a, em.TMP1, op, uns);
    }
    pub fn fpCmp(self: *Emitter, a: u8, b: u8, op: em.Op) !em.Cond {
        try self.insn(0x1e602000 | (@as(u32, fpr(b)) << 16) | (@as(u32, fpr(a)) << 5));
        return ([_]em.Cond{ .eq, .ult, .ule })[@backingInt(op) - @backingInt(em.Op.eq)];
    }
    pub fn cset(self: *Emitter, dst: u8, cc: em.Cond) !void {
        try self.insn(0x9a9f07e0 | (@as(u32, cc_tbl[@backingInt(cc)] ^ 1) << 12) | gpr(dst));
    }
    pub fn len32(self: *Emitter, dst: u8, src: u8) !void {
        try self.insn(0xb9400400 | (@as(u32, gpr(src)) << 5) | gpr(dst));
    }
    pub fn jmp(self: *Emitter) !usize {
        const p = self.pos();
        try self.insn(0x14000000);
        return p;
    }
    pub fn jcc(self: *Emitter, cc: em.Cond) !usize {
        const p = self.pos();
        try self.insn(0x54000000 | @as(u32, cc_tbl[@backingInt(cc)]));
        return p;
    }
    pub fn jccZero(self: *Emitter, r: u8) !usize {
        try self.insn(0xeb00001f | (@as(u32, 31) << 16) | (@as(u32, gpr(r)) << 5));
        return self.jcc(.eq);
    }
    pub fn patch(self: *Emitter, off: usize, target: usize) !void {
        const d = @divExact(@as(isize, @intCast(target)) - @as(isize, @intCast(off)), 4);
        const cur = std.mem.readInt(u32, self.buf.items[off..][0..4], .little);
        const is_b = (cur & 0xfc000000) == 0x14000000;
        const lim: isize = if (is_b) 0x2000000 else 0x40000;
        if (d < -lim or d >= lim) return error.InvalidForm;
        const di: u32 = @bitCast(@as(i32, @intCast(d)));
        std.mem.writeInt(u32, self.buf.items[off..][0..4], if (is_b) (cur & 0xfc000000) | (di & 0x03ffffff) else (cur & 0xff00001f) | ((di & 0x7ffff) << 5), .little);
    }
    pub fn subCredit(self: *Emitter, n: u32) !usize {
        if (n <= 4095) try self.insn(0xf1000000 | (@as(u32, @as(u12, @intCast(n))) << 10) | (@as(u32, 21) << 5) | 21) else {
            try self.immRaw(15, n);
            try self.insn(0xeb000000 | (@as(u32, 15) << 16) | (@as(u32, 21) << 5) | 21);
        }
        return self.jcc(.lt);
    }
    pub fn storeResumeOff(self: *Emitter, off: u32) !void {
        try self.immRaw(15, off);
        try self.mem64(true, 15, 19, 3);
    }
    pub fn retOk(self: *Emitter, src: u8, fp: bool) !void {
        if (fp) try self.fmov(false, fpr(src), 15) else try self.movRaw(15, gpr(src));
        try self.mem64(true, 21, 19, 0);
        try self.mem64(true, 15, 19, 1);
        try self.immRaw(0, 0);
        try self.epilogue();
    }
    pub fn retYield(self: *Emitter, off: u32) !void {
        try self.mem64(true, 21, 19, 0);
        try self.storeResumeOff(off);
        try self.immRaw(0, 1);
        try self.epilogue();
    }
    pub fn callRt(self: *Emitter, fn_ptr: usize, a: u64, b: u64, c: u64) !usize {
        try self.mem64(true, 21, 19, 0);
        try self.movRaw(0, 19);
        for ([_]u64{ a, b, c }, 1..) |v, i| try self.immRaw(@intCast(i), v);
        try self.immRaw(15, fn_ptr);
        try self.insn(0xd63f01e0);
        try self.mem64(false, 21, 19, 0);
        try self.insn(0xeb00001f | (@as(u32, 31) << 16));
        return self.jcc(.ne);
    }
};
