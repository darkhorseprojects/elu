const std = @import("std");
const builtin = @import("builtin");
const ty = @import("type.zig");
const heap = @import("heap.zig");

pub const TypeId = ty.TypeId;
pub const Op = enum(u8) { add, sub, mul, div, band, bor, bxor, rem, shl, shr, eq, lt, le };
pub const Cond = enum(u4) {
    eq = 0,
    ne = 1,
    lt = 2,
    ge = 3,
    le = 4,
    gt = 5,
    ult = 6,
    uge = 7,
    ule = 8,
    ugt = 9,
    pub fn invert(self: Cond) Cond {
        return @fromBackingInt(@intCast(@backingInt(self) ^ 1));
    }
};
pub const NONE: u16 = std.math.maxInt(u16);
pub const MAX_ARITY: usize = 32;
pub const MAX_SLOTS: usize = 255;
pub const TMP0: u8 = 254;
pub const TMP1: u8 = 255;

const Arch = switch (builtin.cpu.arch) {
    .x86_64 => @import("native/x86_64.zig"),
    .aarch64 => @import("native/aarch64.zig"),
    .riscv64 => @import("native/riscv64.zig"),
    else => @compileError("unsupported target architecture"),
};

pub const ExecCtx = extern struct { credit: i64, result: u64 = 0, resume_ptr: usize = 0, resume_off: u64 = 0, machine: *anyopaque };
pub const NativeFn = *const fn (*ExecCtx, [*]u64) callconv(.c) u32;
pub const Fn = struct {
    sig: TypeId,
    code: []u8,
    slots: []const TypeId,
    captures: []const TypeId,
    src: []const u8 = "",
    yield_offs: []const u32 = &.{},
    fn_idx: u32 = 0,
    slab_fns: []const *Fn = &.{},
    pub fn call(self: *const Fn, ctx: *ExecCtx, slots: [*]u64) u32 {
        return @as(NativeFn, @ptrCast(@alignCast(self.code.ptr)))(ctx, slots);
    }
    pub fn yieldIdx(self: *const Fn, off: u32) ?u32 {
        return if (std.mem.indexOfScalar(u32, self.yield_offs, off)) |i| @intCast(i) else null;
    }
};

pub const CodePool = struct {
    gpa: std.mem.Allocator,
    pages: std.ArrayList([]align(heap.PAGE) u8) = .empty,
    pub fn deinit(self: *CodePool) void {
        for (self.pages.items) |p| heap.vmRelease(p);
        self.pages.deinit(self.gpa);
    }
    pub fn publish(self: *CodePool, bytes: []const u8) ![]align(heap.PAGE) u8 {
        const page = try heap.vmAlloc(bytes.len, true);
        errdefer heap.vmRelease(page);
        @memcpy(page[0..bytes.len], bytes);
        try heap.vmProtect(page, true);
        try self.pages.append(self.gpa, page);
        return page;
    }
};

pub const Slab = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    fns: std.ArrayList(struct { f: *Fn, off: usize }) = .empty,
    pub fn deinit(self: *Slab) void {
        self.buf.deinit(self.gpa);
        self.fns.deinit(self.gpa);
    }
    pub fn add(self: *Slab, arena: std.mem.Allocator, sig: TypeId, bytes: []const u8, slots: []const TypeId, captures: []const TypeId, src: []const u8, yield_offs: []const u32) !*Fn {
        while ((self.buf.items.len & 15) != 0) try self.buf.append(self.gpa, 0);
        const off = self.buf.items.len;
        try self.buf.appendSlice(self.gpa, bytes);
        const f = try arena.create(Fn);
        f.* = .{ .sig = sig, .code = &.{}, .slots = slots, .captures = captures, .src = try arena.dupe(u8, src), .yield_offs = yield_offs };
        try self.fns.append(self.gpa, .{ .f = f, .off = off });
        return f;
    }
    pub fn commit(self: *Slab, pool: *CodePool, arena: std.mem.Allocator) !void {
        const page = try pool.publish(self.buf.items);
        const fns_slice = try arena.alloc(*Fn, self.fns.items.len);
        for (self.fns.items, 0..) |it, i| {
            it.f.code = page[it.off..];
            it.f.fn_idx = @intCast(i);
            it.f.slab_fns = fns_slice;
            fns_slice[i] = it.f;
        }
    }
};

pub const SlotLoc = union(enum) { mem, gpr: u8, fp: u8, imm: u64 };
pub const Slot = struct { ty: TypeId, loc: SlotLoc };
const Stub = struct { patch_off: usize, off: u32 = 0, add_back: u32 = 0, kind: enum { exit, cont, yield, loop } };

pub fn isFastScalar(types: *const ty.Table, t: TypeId) bool {
    const d = types.descs.items[t];
    return d.kind == .int or t == ty.F64 or t == ty.BOOL or t == ty.SYMBOL;
}

pub const Builder = struct {
    gpa: std.mem.Allocator,
    types: *const ty.Table,
    em: Arch.Emitter,
    slots: std.ArrayList(Slot) = .empty,
    nregs: [2]u8 = .{ 0, 0 },
    span_cost: u32 = 0,
    loop_off: usize = 0,
    stubs: std.ArrayList(Stub) = .empty,

    pub fn init(gpa: std.mem.Allocator, types: *const ty.Table) Builder {
        return .{ .gpa = gpa, .types = types, .em = Arch.Emitter.init(gpa) };
    }
    pub fn deinit(self: *Builder) void {
        self.em.deinit();
        self.slots.deinit(self.gpa);
        self.stubs.deinit(self.gpa);
    }
    pub fn slotTy(self: *const Builder, s: u16) TypeId {
        return if (s == NONE) ty.NEVER else self.slots.items[s].ty;
    }
    fn dstReg(self: *const Builder, dst: u16) u8 {
        return switch (self.slots.items[dst].loc) {
            .gpr, .fp => |r| r,
            else => TMP0,
        };
    }
    fn reloadParams(self: *Builder, n: usize) !void {
        for (0..n) |i| switch (self.slots.items[i].loc) {
            .gpr => |g| try self.em.slotMem(false, false, g, @intCast(i)),
            .fp => |f| try self.em.slotMem(false, true, f, @intCast(i)),
            else => {},
        };
    }
    pub fn allocSlot(self: *Builder, t: TypeId) !u16 {
        if (self.slots.items.len >= MAX_SLOTS) return error.InvalidForm;
        const idx: u16 = @intCast(self.slots.items.len);
        var l: SlotLoc = .mem;
        if (!self.types.isRef(t)) {
            const fp = t == ty.F64;
            const k: usize = @intFromBool(fp);
            const cap: u8 = if (fp) Arch.fp_count else Arch.gpr_count;
            if (self.nregs[k] < cap) {
                l = if (fp) .{ .fp = self.nregs[k] } else .{ .gpr = self.nregs[k] };
                self.nregs[k] += 1;
            }
        }
        try self.slots.append(self.gpa, .{ .ty = t, .loc = l });
        return idx;
    }
    pub fn allocImm(self: *Builder, t: TypeId, bits: u64) !u16 {
        if (self.slots.items.len >= MAX_SLOTS) return error.InvalidForm;
        const idx: u16 = @intCast(self.slots.items.len);
        try self.slots.append(self.gpa, .{ .ty = t, .loc = .{ .imm = bits } });
        self.span_cost += 1;
        return idx;
    }
    pub fn begin(self: *Builder, nparams: usize) !void {
        try self.em.prologue();
        try self.reloadParams(nparams);
        self.loop_off = self.em.pos();
    }
    fn loadVal(self: *Builder, fp: bool, s: u16, tmp: u8) !u8 {
        return switch (self.slots.items[s].loc) {
            .gpr, .fp => |r| r,
            .imm => |v| blk: {
                try self.em.movImm(fp, tmp, v);
                break :blk tmp;
            },
            .mem => blk: {
                try self.em.slotMem(false, fp, tmp, s);
                break :blk tmp;
            },
        };
    }
    fn storeVal(self: *Builder, fp: bool, dst: u16, r: u8) !void {
        switch (self.slots.items[dst].loc) {
            .gpr => |g| try self.em.mov(false, g, r),
            .fp => |f| try self.em.mov(true, f, r),
            else => try self.em.slotMem(true, fp, r, dst),
        }
    }
    pub fn syncAll(self: *Builder, store: bool) !void {
        for (self.slots.items, 0..) |sl, i| switch (sl.loc) {
            .gpr => |g| try self.em.slotMem(store, false, g, @intCast(i)),
            .fp => |f| try self.em.slotMem(store, true, f, @intCast(i)),
            .imm => |v| if (store) {
                try self.em.movImm(false, TMP0, v);
                try self.em.slotMem(true, false, TMP0, @intCast(i));
            },
            .mem => {},
        };
    }
    pub fn emitMov(self: *Builder, dst: u16, src: u16) !void {
        if (dst == src) return;
        self.span_cost += 1;
        const fp = self.slotTy(dst) == ty.F64;
        try self.storeVal(fp, dst, try self.loadVal(fp, src, TMP0));
    }
    pub fn emitBin(self: *Builder, op: Op, t: TypeId, a: u16, b: u16) !u16 {
        if (self.span_cost >= 1024) {
            const cost = self.span_cost;
            self.span_cost = 0;
            try self.stubs.append(self.gpa, .{ .patch_off = try self.em.subCredit(cost), .off = @intCast(self.em.pos()), .add_back = cost, .kind = .yield });
        }
        self.span_cost += 1;
        const dst = try self.allocSlot(t);
        const fp = t == ty.F64;
        const ra = try self.loadVal(fp, a, TMP0);
        const dr = self.dstReg(dst);
        if (fp) try self.em.fpAlu(op, dr, ra, try self.loadVal(true, b, TMP1)) else {
            if (op != .mul and self.slots.items[b].loc == .imm and self.slots.items[b].loc.imm <= 0x7fff_ffff) try self.em.aluImm(op, dr, ra, @intCast(self.slots.items[b].loc.imm)) else try self.em.alu(op, dr, ra, try self.loadVal(false, b, TMP1));
            const dd = self.types.descs.items[t];
            if (dd.kind == .int and dd.bits < 64) try self.em.narrow(dr, dd.bits, dd.signed);
        }
        try self.storeVal(fp, dst, dr);
        return dst;
    }
    pub fn emitCmpCond(self: *Builder, op: Op, a: u16, b: u16) !Cond {
        self.span_cost += 1;
        const at = self.slotTy(a);
        if (at == ty.F64) return self.em.fpCmp(try self.loadVal(true, a, TMP0), try self.loadVal(true, b, TMP1), op);
        const uns = self.types.descs.items[at].kind == .int and !self.types.descs.items[at].signed;
        const ra = try self.loadVal(false, a, TMP0);
        if (self.slots.items[b].loc == .imm and self.slots.items[b].loc.imm <= 0x7fff_ffff) return self.em.cmpImm(ra, @intCast(self.slots.items[b].loc.imm), op, uns);
        return self.em.cmp(ra, try self.loadVal(false, b, TMP1), op, uns);
    }
    pub fn emitCmp(self: *Builder, op: Op, a: u16, b: u16) !u16 {
        const cc = try self.emitCmpCond(op, a, b);
        const dst = try self.allocSlot(ty.BOOL);
        const dr = self.dstReg(dst);
        try self.em.cset(dr, cc);
        try self.storeVal(false, dst, dr);
        return dst;
    }
    pub fn emitLen(self: *Builder, obj: u16) !u16 {
        self.span_cost += 1;
        const dst = try self.allocSlot(ty.U64);
        const dr = self.dstReg(dst);
        try self.em.len32(dr, try self.loadVal(false, obj, TMP1));
        try self.storeVal(false, dst, dr);
        return dst;
    }
    pub fn emitFieldGet(self: *Builder, obj: u16, fi: u16, ft: TypeId) !u16 {
        self.span_cost += 1;
        const dst = try self.allocSlot(ft);
        const fp = ft == ty.F64;
        const dr = self.dstReg(dst);
        try self.em.fieldMem(false, fp, dr, try self.loadVal(false, obj, TMP1), fi);
        try self.storeVal(fp, dst, dr);
        return dst;
    }
    pub fn emitFieldSet(self: *Builder, obj: u16, fi: u16, val: u16) !u16 {
        self.span_cost += 1;
        const fp = self.slotTy(val) == ty.F64;
        try self.em.fieldMem(true, fp, try self.loadVal(fp, val, TMP0), try self.loadVal(false, obj, TMP1), fi);
        return obj;
    }
    pub fn emitBrFalse(self: *Builder, cs: u16) !usize {
        self.span_cost += 1;
        return self.em.jccZero(try self.loadVal(false, cs, TMP0));
    }
    pub fn emitTailSelf(self: *Builder, args: []const u16) !void {
        const cost = self.span_cost + @as(u32, @intCast(1 + args.len));
        self.span_cost = 0;
        try self.stubs.append(self.gpa, .{ .patch_off = try self.em.subCredit(cost), .add_back = cost, .kind = .loop });
        var conflict = false;
        for (args, 0..) |ai, i| {
            if (ai == i or std.meta.eql(self.slots.items[i].loc, self.slots.items[ai].loc)) continue;
            for (args[i + 1 ..]) |aj| if (std.meta.eql(self.slots.items[i].loc, self.slots.items[aj].loc)) {
                conflict = true;
            };
        }
        if (conflict) {
            for (args, 0..) |ai, i| {
                const fp = self.slotTy(@intCast(i)) == ty.F64;
                try self.em.slotMem(true, fp, try self.loadVal(fp, ai, TMP0), @intCast(i));
            }
            try self.reloadParams(args.len);
        } else for (args, 0..) |ai, i| if (ai != i) {
            const fp = self.slotTy(@intCast(i)) == ty.F64;
            try self.storeVal(fp, @intCast(i), try self.loadVal(fp, ai, TMP0));
        };
        self.em.patch(try self.em.jmp(), self.loop_off);
    }
    pub fn emitRet(self: *Builder, slot: u16) !void {
        const cost = self.span_cost + 1;
        self.span_cost = 0;
        try self.stubs.append(self.gpa, .{ .patch_off = try self.em.subCredit(cost), .off = @intCast(self.em.pos()), .add_back = cost, .kind = .yield });
        const fp = self.slotTy(slot) == ty.F64;
        try self.em.retOk(try self.loadVal(fp, slot, TMP0), fp);
    }
    pub fn emitRtCall(self: *Builder, fn_ptr: usize, a: u64, b: u64, c: u64, cost: u32, resumable: bool) !void {
        const total = self.span_cost + cost;
        self.span_cost = 0;
        if (total > 0) try self.stubs.append(self.gpa, .{ .patch_off = try self.em.subCredit(total), .off = @intCast(self.em.pos()), .add_back = total, .kind = .yield });
        try self.syncAll(true);
        const ex = try self.em.callRt(fn_ptr, a, b, c);
        try self.stubs.append(self.gpa, .{ .patch_off = ex, .off = @intCast(self.em.pos()), .kind = if (resumable) .cont else .exit });
        try self.syncAll(false);
    }
    pub fn finish(self: *Builder, arena: std.mem.Allocator, slab: *Slab, sig: TypeId, captures: []const TypeId, src: []const u8) !*Fn {
        const exit_off = self.em.pos();
        try self.em.epilogue();
        var loop_reload: u32 = 0;
        for (self.stubs.items) |st| if (st.kind == .loop) {
            loop_reload = @intCast(self.em.pos());
            try self.syncAll(false);
            self.em.patch(try self.em.jmp(), self.loop_off);
            break;
        };
        var yoffs: std.ArrayList(u32) = .empty;
        try yoffs.append(arena, 0);
        for (self.stubs.items) |st| switch (st.kind) {
            .exit => self.em.patch(st.patch_off, exit_off),
            .cont => {
                try yoffs.append(arena, st.off);
                self.em.patch(st.patch_off, self.em.pos());
                try self.em.storeResumeOff(st.off);
                try self.em.epilogue();
            },
            .yield, .loop => {
                const target: u32 = if (st.kind == .loop) loop_reload else blk: {
                    const r: u32 = @intCast(self.em.pos());
                    try self.syncAll(false);
                    self.em.patch(try self.em.jmp(), st.off);
                    break :blk r;
                };
                try yoffs.append(arena, target);
                self.em.patch(st.patch_off, self.em.pos());
                try self.em.addCredit(st.add_back);
                try self.syncAll(true);
                try self.em.retYield(target);
            },
        };
        const stys = try arena.alloc(TypeId, self.slots.items.len);
        for (self.slots.items, 0..) |sl, i| stys[i] = sl.ty;
        return slab.add(arena, sig, self.em.buf.items, stys, captures, src, yoffs.items);
    }
};
