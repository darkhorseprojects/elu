const std = @import("std");
const builtin = @import("builtin");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const heap = @import("heap.zig");

pub const TypeId = ty.TypeId;
pub const Op = enum(u8) {
    add,
    sub,
    mul,
    div,
    band,
    bor,
    bxor,
    rem,
    shl,
    shr,
    eq,
    lt,
    le,
    pub fn toCond(self: Op, uns: bool) Cond {
        return if (self == .eq) .eq else if (self == .lt) (if (uns) .ult else .lt) else (if (uns) .ule else .le);
    }
};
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
comptime {
    std.debug.assert(@sizeOf(ExecCtx) == 40);
    std.debug.assert(@offsetOf(ExecCtx, "credit") == 0);
    std.debug.assert(@offsetOf(ExecCtx, "result") == 8);
    std.debug.assert(@offsetOf(ExecCtx, "resume_ptr") == 16);
    std.debug.assert(@offsetOf(ExecCtx, "resume_off") == 24);
    std.debug.assert(@offsetOf(ExecCtx, "machine") == 32);
}
pub const NativeFn = *const fn (*ExecCtx, [*]u64) callconv(.c) u32;
pub const YieldKind = enum(u8) { entry, fuel, call };
pub const YieldPoint = struct { off: u32 = 0, kind: YieldKind = .fuel, live_refs: u256 = 0, init_slots: u256 = 0, ret_slot: u32 = std.math.maxInt(u32) };
pub const Import = struct { space: []const u8, name: []const u8, src: []const u8 };

pub const CodeUnit = struct {
    rt: *elu.Runtime,
    arena: std.heap.ArenaAllocator,
    page: []align(heap.PAGE) u8 = &.{},
    fns: []const *Fn = &.{},
    imports: []const Import = &.{},
    refs: u32 = 1,
    budget_used: usize = 0,
    budget_max: usize = std.math.maxInt(usize),
    root_src: []const u8 = "",
    env_graph: []const u8 = "",
    expected: ?TypeId = null,
    has_ext_bindings: bool = false,

    const vtable: std.mem.Allocator.VTable = .{ .alloc = uAlloc, .resize = uResize, .remap = std.mem.Allocator.noRemap, .free = uFree };
    fn uAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CodeUnit = @ptrCast(@alignCast(ctx));
        if (self.byteSize() +| len > self.budget_max) return null;
        const p = self.rt.gpa.rawAlloc(len, alignment, ra) orelse return null;
        self.budget_used += len;
        return p;
    }
    fn uResize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *CodeUnit = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len and self.byteSize() +| (new_len - mem.len) > self.budget_max) return false;
        if (!self.rt.gpa.rawResize(mem, alignment, new_len, ra)) return false;
        self.budget_used = self.budget_used + new_len - mem.len;
        return true;
    }
    fn uFree(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *CodeUnit = @ptrCast(@alignCast(ctx));
        self.rt.gpa.rawFree(mem, alignment, ra);
        self.budget_used -|= mem.len;
    }

    pub fn create(rt: *elu.Runtime, max_bytes: usize) !*CodeUnit {
        if (@sizeOf(CodeUnit) > max_bytes) return error.OutOfMemory;
        const u = try rt.gpa.create(CodeUnit);
        u.* = .{ .rt = rt, .arena = undefined, .budget_used = @sizeOf(CodeUnit), .budget_max = max_bytes };
        u.arena = std.heap.ArenaAllocator.init(.{ .ptr = @ptrCast(u), .vtable = &vtable });
        rt.live_units += 1;
        return u;
    }
    pub fn byteSize(self: *const CodeUnit) usize {
        return self.budget_used + self.page.len;
    }
    pub fn retain(self: *CodeUnit) void {
        self.refs += 1;
    }
    pub fn release(self: *CodeUnit) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        if (self.page.len > 0) {
            self.rt.code_bytes -= self.page.len;
            heap.vmRelease(self.page);
        }
        self.rt.live_units -= 1;
        const gpa = self.rt.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

pub const Fn = struct {
    sig: TypeId,
    code: []u8,
    slots: []const TypeId,
    captures: []const TypeId,
    src: []const u8 = "",
    origin: []const u8 = "",
    name: []const u8 = "",
    src_line: u32 = 1,
    yields: []const YieldPoint = &.{},
    fn_idx: u32 = 0,
    unit: *CodeUnit,
    pub fn call(self: *const Fn, ctx: *ExecCtx, slots: [*]u64) u32 {
        return @as(NativeFn, @ptrCast(@alignCast(self.code.ptr)))(ctx, slots);
    }
    pub fn yieldIdx(self: *const Fn, off: u32) ?u32 {
        for (self.yields, 0..) |y, i| if (y.off == off) return @intCast(i);
        return null;
    }
};

pub const Stage = struct {
    alloc: std.mem.Allocator,
    unit: *CodeUnit,
    buf: std.ArrayList(u8) = .empty,
    fns: std.ArrayList(struct { f: *Fn, off: usize }) = .empty,
    pub fn deinit(self: *Stage) void {
        self.buf.deinit(self.alloc);
        self.fns.deinit(self.alloc);
    }
    pub fn add(self: *Stage, sig: TypeId, bytes: []const u8, slots: []const TypeId, captures: []const TypeId, src: []const u8, origin: []const u8, name: []const u8, src_line: u32, yields: []const YieldPoint) !*Fn {
        while ((self.buf.items.len & 15) != 0) try self.buf.append(self.alloc, 0);
        const off = self.buf.items.len;
        try self.buf.appendSlice(self.alloc, bytes);
        const a = self.unit.arena.allocator();
        const f = try a.create(Fn);
        f.* = .{ .sig = sig, .code = &.{}, .slots = slots, .captures = captures, .src = try a.dupe(u8, src), .origin = if (origin.len > 0) try a.dupe(u8, origin) else "", .name = if (name.len > 0) try a.dupe(u8, name) else "", .src_line = src_line, .yields = yields, .unit = self.unit };
        try self.fns.append(self.alloc, .{ .f = f, .off = off });
        return f;
    }
    pub fn commit(self: *Stage, max_code_bytes: usize) !void {
        const fns_slice = try self.unit.arena.allocator().alloc(*Fn, self.fns.items.len);
        const need = std.mem.alignForward(usize, @max(self.buf.items.len, heap.PAGE), heap.PAGE);
        if (self.unit.rt.code_bytes + need > max_code_bytes or self.unit.byteSize() +| need > self.unit.budget_max) return error.OutOfMemory;
        const page = try heap.vmAlloc(self.buf.items.len, true);
        errdefer heap.vmRelease(page);
        @memcpy(page[0..self.buf.items.len], self.buf.items);
        try heap.vmProtect(page, true);
        for (self.fns.items, 0..) |it, i| {
            it.f.code = page[it.off..];
            it.f.fn_idx = @intCast(i);
            fns_slice[i] = it.f;
        }
        self.unit.page = page;
        self.unit.fns = fns_slice;
        self.unit.rt.code_bytes += page.len;
        std.debug.assert(self.unit.byteSize() <= self.unit.budget_max);
    }
};

pub const SlotLoc = union(enum) { mem, gpr: u8, fp: u8, imm: u64 };
pub const Slot = struct { ty: TypeId, loc: SlotLoc };
const Stub = struct { patch_off: usize, yp: YieldPoint = .{}, kind: enum { exit, cont, yield, loop } };

pub fn isFastScalar(types: *const ty.Table, t: TypeId) bool {
    return types.descs.items[t].kind == .int or t == ty.F64 or t == ty.BOOL or t == ty.SYMBOL;
}

pub const Builder = struct {
    alloc: std.mem.Allocator,
    types: *const ty.Table,
    em: Arch.Emitter,
    slots: std.ArrayList(Slot) = .empty,
    nregs: [2]u8 = .{ 0, 0 },
    span_cost: u32 = 0,
    loop_off: usize = 0,
    live_refs: u256 = 0,
    param_refs: u256 = 0,
    init_slots: u256 = 0,
    param_init: u256 = 0,
    stubs: std.ArrayList(Stub) = .empty,

    pub fn init(alloc: std.mem.Allocator, types: *const ty.Table) Builder {
        return .{ .alloc = alloc, .types = types, .em = Arch.Emitter.init(alloc) };
    }
    pub fn deinit(self: *Builder) void {
        self.em.deinit();
        self.slots.deinit(self.alloc);
        self.stubs.deinit(self.alloc);
    }
    pub fn slotTy(self: *const Builder, s: u16) TypeId {
        return if (s == NONE) ty.NEVER else self.slots.items[s].ty;
    }
    pub fn markLive(self: *Builder, s: u16) void {
        if (s >= self.slots.items.len) return;
        const bit = @as(u256, 1) << @intCast(s);
        self.init_slots |= bit;
        const t = self.slots.items[s].ty;
        if (self.types.isRef(t) and self.types.descs.items[t].kind != .opt) self.live_refs |= bit;
    }
    fn dstReg(self: *const Builder, dst: u16) u8 {
        return switch (self.slots.items[dst].loc) {
            .gpr, .fp => |r| r,
            else => TMP0,
        };
    }
    fn imm31(self: *const Builder, s: u16) ?i32 {
        return if (self.slots.items[s].loc == .imm and self.slots.items[s].loc.imm <= 0x7fff_ffff) @intCast(self.slots.items[s].loc.imm) else null;
    }
    pub fn allocSlot(self: *Builder, t: TypeId) !u16 {
        if (self.slots.items.len >= MAX_SLOTS) return error.InvalidForm;
        var l: SlotLoc = .mem;
        if (!self.types.isRef(t)) {
            const fp = t == ty.F64;
            const k: usize = @intFromBool(fp);
            if (self.nregs[k] < (if (fp) Arch.fp_count else Arch.gpr_count)) {
                l = if (fp) .{ .fp = self.nregs[k] } else .{ .gpr = self.nregs[k] };
                self.nregs[k] += 1;
            }
        }
        try self.slots.append(self.alloc, .{ .ty = t, .loc = l });
        return @intCast(self.slots.items.len - 1);
    }
    pub fn allocImm(self: *Builder, t: TypeId, bits: u64) !u16 {
        if (self.slots.items.len >= MAX_SLOTS) return error.InvalidForm;
        try self.slots.append(self.alloc, .{ .ty = t, .loc = .{ .imm = bits } });
        self.span_cost += 1;
        const s: u16 = @intCast(self.slots.items.len - 1);
        self.init_slots |= @as(u256, 1) << @intCast(s);
        return s;
    }
    pub fn begin(self: *Builder, nparams: usize) !void {
        for (0..nparams) |i| self.markLive(@intCast(i));
        self.param_refs = self.live_refs;
        self.param_init = self.init_slots;
        try self.em.prologue();
        try self.syncRange(false, nparams);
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
                try self.em.mem(false, fp, tmp, null, s);
                break :blk tmp;
            },
        };
    }
    fn storeVal(self: *Builder, fp: bool, dst: u16, r: u8) !void {
        switch (self.slots.items[dst].loc) {
            .gpr => |g| try self.em.mov(false, g, r),
            .fp => |f| try self.em.mov(true, f, r),
            else => try self.em.mem(true, fp, r, null, dst),
        }
    }
    fn syncRange(self: *Builder, store: bool, n: usize) !void {
        for (self.slots.items[0..n], 0..) |sl, i| switch (sl.loc) {
            .gpr => |g| try self.em.mem(store, false, g, null, @intCast(i)),
            .fp => |f| try self.em.mem(store, true, f, null, @intCast(i)),
            .imm => |v| if (store) {
                try self.em.movImm(false, TMP0, v);
                try self.em.mem(true, false, TMP0, null, @intCast(i));
            },
            .mem => {},
        };
    }
    pub fn flushCost(self: *Builder, extra: u32, kind: @FieldType(Stub, "kind"), refs: u256, inits: u256) !void {
        const cost = self.span_cost + extra;
        self.span_cost = 0;
        if (cost > 0) try self.stubs.append(self.alloc, .{ .patch_off = try self.em.subCredit(cost), .yp = .{ .off = @intCast(self.em.pos()), .live_refs = refs, .init_slots = inits }, .kind = kind });
    }
    pub fn emitMov(self: *Builder, dst: u16, src: u16) !void {
        if (dst == src) return;
        self.span_cost += 1;
        const fp = self.slotTy(dst) == ty.F64;
        try self.storeVal(fp, dst, try self.loadVal(fp, src, TMP0));
        self.markLive(dst);
    }
    pub fn emitBin(self: *Builder, op: Op, t: TypeId, a: u16, b: u16) !u16 {
        if (self.span_cost >= 1024) try self.flushCost(0, .yield, self.live_refs, self.init_slots);
        self.span_cost += 1;
        const dst = try self.allocSlot(t);
        const fp = t == ty.F64;
        const ra = try self.loadVal(fp, a, TMP0);
        const dr = self.dstReg(dst);
        if (fp) try self.em.fpAlu(op, dr, ra, try self.loadVal(true, b, TMP1)) else {
            if (op != .mul) if (self.imm31(b)) |im| try self.em.aluImm(op, dr, ra, im) else try self.em.alu(op, dr, ra, try self.loadVal(false, b, TMP1)) else try self.em.alu(op, dr, ra, try self.loadVal(false, b, TMP1));
            const dd = self.types.descs.items[t];
            if (dd.kind == .int and dd.bits < 64) try self.em.narrow(dr, dd.bits, dd.signed);
        }
        try self.storeVal(fp, dst, dr);
        self.markLive(dst);
        return dst;
    }
    pub fn emitCmpCond(self: *Builder, op: Op, a: u16, b: u16) !Cond {
        self.span_cost += 1;
        const at = self.slotTy(a);
        if (at == ty.F64) return self.em.fpCmp(try self.loadVal(true, a, TMP0), try self.loadVal(true, b, TMP1), op);
        const uns = self.types.descs.items[at].kind == .int and !self.types.descs.items[at].signed;
        const ra = try self.loadVal(false, a, TMP0);
        return if (self.imm31(b)) |im| self.em.cmpImm(ra, im, op, uns) else self.em.cmp(ra, try self.loadVal(false, b, TMP1), op, uns);
    }
    pub fn emitCmp(self: *Builder, op: Op, a: u16, b: u16) !u16 {
        const cc = try self.emitCmpCond(op, a, b);
        const dst = try self.allocSlot(ty.BOOL);
        const dr = self.dstReg(dst);
        try self.em.cset(dr, cc);
        try self.storeVal(false, dst, dr);
        self.markLive(dst);
        return dst;
    }
    pub fn emitLen(self: *Builder, obj: u16) !u16 {
        self.span_cost += 1;
        const dst = try self.allocSlot(ty.U64);
        const dr = self.dstReg(dst);
        try self.em.len32(dr, try self.loadVal(false, obj, TMP1));
        try self.storeVal(false, dst, dr);
        self.markLive(dst);
        return dst;
    }
    pub fn emitFieldGet(self: *Builder, obj: u16, fi: u16, ft: TypeId) !u16 {
        self.span_cost += 1;
        const dst = try self.allocSlot(ft);
        const fp = ft == ty.F64;
        const dr = self.dstReg(dst);
        try self.em.mem(false, fp, dr, try self.loadVal(false, obj, TMP1), fi);
        try self.storeVal(fp, dst, dr);
        self.markLive(dst);
        return dst;
    }
    pub fn emitFieldSet(self: *Builder, obj: u16, fi: u16, val: u16) !u16 {
        self.span_cost += 1;
        const fp = self.slotTy(val) == ty.F64;
        try self.em.mem(true, fp, try self.loadVal(fp, val, TMP0), try self.loadVal(false, obj, TMP1), fi);
        return obj;
    }
    pub fn emitBrFalse(self: *Builder, cs: u16) !usize {
        self.span_cost += 1;
        return self.em.jccZero(try self.loadVal(false, cs, TMP0));
    }
    pub fn emitTailSelf(self: *Builder, args: []const u16) !void {
        var conflict = false;
        for (args, 0..) |ai, i| if (ai != i) for (args[i + 1 ..]) |aj| if (aj == i) {
            conflict = true;
        };
        if (conflict) {
            var tmps: [MAX_ARITY]u16 = undefined;
            for (args, 0..) |ai, i| if (ai != i) {
                tmps[i] = try self.allocSlot(self.slotTy(@intCast(i)));
                try self.emitMov(tmps[i], ai);
            };
            for (args, 0..) |ai, i| if (ai != i) try self.emitMov(@intCast(i), tmps[i]);
        } else for (args, 0..) |ai, i| if (ai != i) try self.emitMov(@intCast(i), ai);
        try self.flushCost(1, .loop, self.param_refs, self.param_init);
        try self.em.patch(try self.em.jmp(), self.loop_off);
    }
    pub fn emitRet(self: *Builder, slot: u16) !void {
        try self.flushCost(1, .yield, self.live_refs, self.init_slots);
        const fp = self.slotTy(slot) == ty.F64;
        try self.em.retOk(try self.loadVal(fp, slot, TMP0), fp);
    }
    pub fn emitRtCall(self: *Builder, fn_ptr: usize, a: u64, b: u64, c: u64, cost: u32, resumable: bool, ret_slot: u32) !void {
        try self.flushCost(cost, .yield, self.live_refs, self.init_slots);
        try self.syncRange(true, self.slots.items.len);
        const ex = try self.em.callRt(fn_ptr, a, b, c);
        try self.stubs.append(self.alloc, .{ .patch_off = ex, .yp = .{ .off = @intCast(self.em.pos()), .kind = .call, .live_refs = self.live_refs, .init_slots = self.init_slots, .ret_slot = ret_slot }, .kind = if (resumable) .cont else .exit });
        try self.syncRange(false, self.slots.items.len);
    }
    pub fn finish(self: *Builder, stage: *Stage, sig: TypeId, captures: []const TypeId, src: []const u8, origin: []const u8, name: []const u8, src_line: u32) !*Fn {
        const arena = stage.unit.arena.allocator();
        const exit_off = self.em.pos();
        try self.em.epilogue();
        var loop_reload: u32 = 0;
        for (self.stubs.items) |st| if (st.kind == .loop) {
            loop_reload = @intCast(self.em.pos());
            try self.syncRange(false, self.slots.items.len);
            try self.em.patch(try self.em.jmp(), self.loop_off);
            break;
        };
        var ypts: std.ArrayList(YieldPoint) = .empty;
        try ypts.append(arena, .{ .off = 0, .kind = .entry, .live_refs = self.param_refs, .init_slots = self.param_init });
        for (self.stubs.items) |st| switch (st.kind) {
            .exit => try self.em.patch(st.patch_off, exit_off),
            .cont => {
                try ypts.append(arena, st.yp);
                try self.em.patch(st.patch_off, self.em.pos());
                try self.em.storeResumeOff(st.yp.off);
                try self.em.epilogue();
            },
            .yield, .loop => {
                const target: u32 = if (st.kind == .loop) loop_reload else blk: {
                    const r: u32 = @intCast(self.em.pos());
                    try self.syncRange(false, self.slots.items.len);
                    try self.em.patch(try self.em.jmp(), st.yp.off);
                    break :blk r;
                };
                try ypts.append(arena, .{ .off = target, .kind = .fuel, .live_refs = st.yp.live_refs, .init_slots = st.yp.init_slots });
                try self.em.patch(st.patch_off, self.em.pos());
                try self.syncRange(true, self.slots.items.len);
                try self.em.retYield(target);
            },
        };
        const stys = try arena.alloc(TypeId, self.slots.items.len);
        for (self.slots.items, 0..) |sl, i| stys[i] = sl.ty;
        return stage.add(sig, self.em.buf.items, stys, captures, src, origin, name, src_line, ypts.items);
    }
};
