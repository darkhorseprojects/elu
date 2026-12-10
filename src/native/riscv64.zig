const std = @import("std");
const em = @import("../emit.zig");

const gpr_map = [_]u5{ 12, 13, 14, 15, 16, 17 };
pub const gpr_count: usize = gpr_map.len;
pub const fp_count: usize = 6;
fn gpr(id: u8) u5 {
    return if (id == em.TMP0) 5 else if (id == em.TMP1) 6 else gpr_map[id];
}
fn fpr(id: u8) u5 {
    return if (id == em.TMP0) 6 else if (id == em.TMP1) 7 else @intCast(id);
}
const alu_f3 = [_]u3{ 0, 0, 0, 0, 7, 6, 4 };
const alu_f7 = [_]u7{ 0, 0x20, 1, 0, 0, 0, 0 };
const fp_f7 = [_]u7{ 1, 5, 9, 0x0d, 0, 0, 0 };
const br_f3 = [_]u3{ 0, 1, 4, 5, 5, 4, 6, 7, 7, 6 };
const br_swap = [_]bool{ false, false, false, false, true, true, false, false, true, true };
const save_regs = [_]u5{ 18, 9, 8, 1 };

pub const Emitter = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    ca: u5 = 0,
    cb: u5 = 0,
    cfp: bool = false,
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
    fn rT(self: *Emitter, op: u7, rd: u5, f3: u3, r1: u5, r2: u5, f7: u7) !void {
        try self.insn((@as(u32, f7) << 25) | (@as(u32, r2) << 20) | (@as(u32, r1) << 15) | (@as(u32, f3) << 12) | (@as(u32, rd) << 7) | op);
    }
    fn iT(self: *Emitter, op: u7, rd: u5, f3: u3, r1: u5, imm: i12) !void {
        try self.insn((@as(u32, @as(u12, @bitCast(imm))) << 20) | (@as(u32, r1) << 15) | (@as(u32, f3) << 12) | (@as(u32, rd) << 7) | op);
    }
    fn sT(self: *Emitter, r1: u5, r2: u5, imm: i12) !void {
        const u: u32 = @as(u12, @bitCast(imm));
        try self.insn(((u >> 5) << 25) | (@as(u32, r2) << 20) | (@as(u32, r1) << 15) | (@as(u32, 3) << 12) | ((u & 0x1f) << 7) | 0x23);
    }
    fn fmv(self: *Emitter, to_fp: bool, fr: u5, gr: u5) !void {
        try self.rT(0x53, if (to_fp) fr else gr, 0, if (to_fp) gr else fr, 0, if (to_fp) 0x79 else 0x71);
    }
    fn li64(self: *Emitter, rd: u5, val: u64) !void {
        const sv: i64 = @bitCast(val);
        if (sv >= -2048 and sv <= 2047) return self.iT(0x13, rd, 0, 0, @intCast(sv));
        try self.iT(0x13, rd, 0, 0, @intCast(val >> 55));
        inline for ([_]u6{ 44, 33, 22, 11, 0 }) |sh| {
            try self.iT(0x13, rd, 1, rd, 11);
            const ch: u12 = @intCast((val >> sh) & 0x7ff);
            if (ch != 0) try self.iT(0x13, rd, 6, rd, @bitCast(ch));
        }
    }
    fn bC(self: *Emitter, f3: u3, r1: u5, r2: u5) !usize {
        const p = self.pos();
        try self.insn((@as(u32, r2) << 20) | (@as(u32, r1) << 15) | (@as(u32, f3) << 12) | 0x63);
        return p;
    }

    pub fn prologue(self: *Emitter) !void {
        try self.iT(0x13, 2, 0, 2, -32);
        for (save_regs, 0..) |r, i| try self.sT(2, r, @intCast(i * 8));
        try self.iT(0x13, 8, 0, 10, 0);
        try self.iT(0x13, 9, 0, 11, 0);
        try self.iT(0x03, 18, 3, 8, 0);
        try self.iT(0x03, 5, 3, 8, 16);
        const p = try self.bC(0, 5, 0);
        try self.iT(0x67, 0, 0, 5, 0);
        try self.patch(p, self.pos());
    }
    pub fn epilogue(self: *Emitter) !void {
        for (save_regs, 0..) |r, i| try self.iT(0x03, r, 3, 2, @intCast(i * 8));
        try self.iT(0x13, 2, 0, 2, 32);
        try self.iT(0x67, 0, 0, 1, 0);
    }
    pub fn mem(self: *Emitter, store: bool, fp: bool, reg: u8, base: ?u8, idx: u16) !void {
        const bh: u5 = if (base) |b| gpr(b) else 9;
        const raw: u32 = (if (base != null) @as(u32, idx) + 2 else idx) * 8;
        if (raw > std.math.maxInt(i12)) return error.InvalidForm;
        const off: i12 = @intCast(raw);
        if (!fp) return if (store) self.sT(bh, gpr(reg), off) else self.iT(0x03, gpr(reg), 3, bh, off);
        if (store) {
            try self.fmv(false, fpr(reg), 5);
            try self.sT(bh, 5, off);
        } else {
            try self.iT(0x03, 5, 3, bh, off);
            try self.fmv(true, fpr(reg), 5);
        }
    }
    pub fn mov(self: *Emitter, fp: bool, dst: u8, src: u8) !void {
        if (fp) {
            if (fpr(dst) != fpr(src)) try self.rT(0x53, fpr(dst), 0, fpr(src), fpr(src), 0x11);
        } else if (gpr(dst) != gpr(src)) try self.iT(0x13, gpr(dst), 0, gpr(src), 0);
    }
    pub fn movImm(self: *Emitter, fp: bool, dst: u8, val: u64) !void {
        if (!fp) return self.li64(gpr(dst), val);
        try self.li64(5, val);
        try self.fmv(true, fpr(dst), 5);
    }
    pub fn alu(self: *Emitter, op: em.Op, dst: u8, a: u8, b: u8) !void {
        try self.rT(0x33, gpr(dst), alu_f3[@backingInt(op)], gpr(a), gpr(b), alu_f7[@backingInt(op)]);
    }
    pub fn aluImm(self: *Emitter, op: em.Op, dst: u8, a: u8, imm: i32) !void {
        try self.li64(6, @bitCast(@as(i64, imm)));
        try self.alu(op, dst, a, em.TMP1);
    }
    pub fn narrow(self: *Emitter, dst: u8, bits: u8, signed: bool) !void {
        const r = gpr(dst);
        const sh: u12 = @intCast(64 - bits);
        try self.iT(0x13, r, 1, r, @bitCast(sh));
        try self.iT(0x13, r, 5, r, @bitCast((if (signed) @as(u12, 0x400) else 0) | sh));
    }
    pub fn fpAlu(self: *Emitter, op: em.Op, dst: u8, a: u8, b: u8) !void {
        try self.rT(0x53, fpr(dst), 7, fpr(a), fpr(b), fp_f7[@backingInt(op)]);
    }
    pub fn cmp(self: *Emitter, a: u8, b: u8, op: em.Op, uns: bool) !em.Cond {
        self.ca = gpr(a);
        self.cb = gpr(b);
        self.cfp = false;
        return op.toCond(uns);
    }
    pub fn cmpImm(self: *Emitter, a: u8, imm: i32, op: em.Op, uns: bool) !em.Cond {
        try self.li64(6, @bitCast(@as(i64, imm)));
        return self.cmp(a, em.TMP1, op, uns);
    }
    pub fn fpCmp(self: *Emitter, a: u8, b: u8, op: em.Op) !em.Cond {
        try self.rT(0x53, 7, ([_]u3{ 2, 1, 0 })[@backingInt(op) - @backingInt(em.Op.eq)], fpr(a), fpr(b), 0x51);
        self.ca = 7;
        self.cb = 0;
        self.cfp = true;
        return .ne;
    }
    pub fn cset(self: *Emitter, dst: u8, cc: em.Cond) !void {
        const dr = gpr(dst);
        if (self.cfp) {
            try self.iT(0x13, dr, 0, 7, 0);
            if (cc == .eq) try self.iT(0x13, dr, 4, dr, 1);
            return;
        }
        if (cc == .eq or cc == .ne) {
            try self.rT(0x33, dr, 4, self.ca, self.cb, 0);
            try self.iT(0x13, dr, 3, dr, 1);
            if (cc == .ne) try self.iT(0x13, dr, 4, dr, 1);
            return;
        }
        const swap = br_swap[@backingInt(cc)];
        try self.rT(0x33, dr, if (@backingInt(cc) >= 6) 3 else 2, if (swap) self.cb else self.ca, if (swap) self.ca else self.cb, 0);
        if (cc == .le or cc == .ule or cc == .ge or cc == .uge) try self.iT(0x13, dr, 4, dr, 1);
    }
    pub fn len32(self: *Emitter, dst: u8, src: u8) !void {
        try self.iT(0x03, gpr(dst), 6, gpr(src), 4);
    }
    pub fn jmp(self: *Emitter) !usize {
        const p = self.pos();
        try self.insn(0x6f);
        return p;
    }
    pub fn jcc(self: *Emitter, cc: em.Cond) !usize {
        const i = @backingInt(cc);
        return self.bC(br_f3[i], if (br_swap[i]) self.cb else self.ca, if (br_swap[i]) self.ca else self.cb);
    }
    pub fn jccZero(self: *Emitter, r: u8) !usize {
        return self.bC(0, gpr(r), 0);
    }
    pub fn patch(self: *Emitter, off: usize, target: usize) !void {
        const disp = @as(isize, @intCast(target)) - @as(isize, @intCast(off));
        const cur = std.mem.readInt(u32, self.buf.items[off..][0..4], .little);
        const is_j = (cur & 0x7f) == 0x6f;
        const lim: isize = if (is_j) 1048576 else 4096;
        if ((disp & 1) != 0 or disp < -lim or disp >= lim) return error.InvalidForm;
        const d: u32 = @bitCast(@as(i32, @intCast(disp)));
        const w = if (is_j) (cur & 0xfff) | (((d >> 20) & 1) << 31) | (((d >> 1) & 0x3ff) << 21) | (((d >> 11) & 1) << 20) | (((d >> 12) & 0xff) << 12) else (cur & 0x01fff07f) | (((d >> 12) & 1) << 31) | (((d >> 5) & 0x3f) << 25) | (((d >> 1) & 0xf) << 8) | (((d >> 11) & 1) << 7);
        std.mem.writeInt(u32, self.buf.items[off..][0..4], w, .little);
    }
    pub fn subCredit(self: *Emitter, n: u32) !usize {
        if (n <= 2048) try self.iT(0x13, 18, 0, 18, -@as(i12, @intCast(n))) else {
            try self.li64(5, n);
            try self.rT(0x33, 18, 0, 18, 5, 0x20);
        }
        return self.bC(4, 18, 0);
    }
    pub fn storeResumeOff(self: *Emitter, off: u32) !void {
        try self.li64(5, off);
        try self.sT(8, 5, 24);
    }
    pub fn retOk(self: *Emitter, src: u8, fp: bool) !void {
        if (fp) try self.fmv(false, fpr(src), 5) else try self.iT(0x13, 5, 0, gpr(src), 0);
        try self.sT(8, 18, 0);
        try self.sT(8, 5, 8);
        try self.iT(0x13, 10, 0, 0, 0);
        try self.epilogue();
    }
    pub fn retYield(self: *Emitter, off: u32) !void {
        try self.sT(8, 18, 0);
        try self.storeResumeOff(off);
        try self.iT(0x13, 10, 0, 0, 1);
        try self.epilogue();
    }
    pub fn callRt(self: *Emitter, fn_ptr: usize, a: u64, b: u64, c: u64) !usize {
        try self.sT(8, 18, 0);
        try self.iT(0x13, 10, 0, 8, 0);
        for ([_]u64{ a, b, c }, 11..) |v, i| try self.li64(@intCast(i), v);
        try self.li64(5, fn_ptr);
        try self.iT(0x67, 1, 0, 5, 0);
        try self.iT(0x03, 18, 3, 8, 0);
        return self.bC(1, 10, 0);
    }
};
