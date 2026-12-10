const std = @import("std");
const builtin = @import("builtin");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const mem = @import("mem.zig");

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
pub const MAX_SLOTS: usize = std.math.maxInt(u16) - 1;
pub const TMP0: u8 = 254;
pub const TMP1: u8 = 255;

const Arch = switch (builtin.cpu.arch) {
    .x86_64 => @import("native/x86_64.zig"),
    .aarch64 => @import("native/aarch64.zig"),
    .riscv64 => @import("native/riscv64.zig"),
    else => @compileError("unsupported arch"),
};
pub const ExecCtx = extern struct { credit: i64, result: u64 = 0, resume_ptr: usize = 0, resume_off: u64 = 0, machine: *anyopaque };
comptime {
    std.debug.assert(@sizeOf(ExecCtx) == 40 and @offsetOf(ExecCtx, "credit") == 0 and @offsetOf(ExecCtx, "result") == 8 and @offsetOf(ExecCtx, "resume_ptr") == 16 and @offsetOf(ExecCtx, "resume_off") == 24 and @offsetOf(ExecCtx, "machine") == 32);
}
pub const NativeFn = *const fn (*ExecCtx, [*]u64) callconv(.c) u32;
pub const YieldKind = enum(u8) { entry, fuel, call };
pub const YieldPoint = struct { off: u32 = 0, kind: YieldKind = .fuel, ret_slot: u32 = std.math.maxInt(u32) };
pub const Import = struct { space: []const u8, name: []const u8, src: []const u8 };
pub const FnMeta = struct { sig: TypeId, captures: []const TypeId, src: []const u8, origin: []const u8, name: []const u8, src_line: u32, mut_mask: u32 = 0, has_effect: bool = false };

pub const CodeUnit = struct {
    rt: *elu.Runtime,
    budget: mem.BudgetAlloc,
    budget_max: usize = std.math.maxInt(usize),
    arena: std.heap.ArenaAllocator = undefined,
    page: []align(mem.PAGE) u8 = &.{},
    fns: []const *Fn = &.{},
    imports: []const Import = &.{},
    root_src: []const u8 = "",
    env_graph: []const u8 = "",
    expected: ?TypeId = null,
    has_ext_bindings: bool = false,
    pub const PendingFn = struct { f: *Fn, off: usize };

    fn availBytes(p: *anyopaque) u64 {
        const self: *const CodeUnit = @ptrCast(@alignCast(p));
        return self.budget_max -| self.byteSize();
    }
    pub fn create(rt: *elu.Runtime, max_bytes: usize) !*CodeUnit {
        if (@sizeOf(CodeUnit) > max_bytes) return error.OutOfMemory;
        const u = try rt.gpa.create(CodeUnit);
        u.* = .{ .rt = rt, .budget = .{ .backing = rt.gpa, .used = @sizeOf(CodeUnit), .ctx = @ptrCast(u), .avail_fn = availBytes }, .budget_max = max_bytes };
        u.arena = std.heap.ArenaAllocator.init(u.budget.allocator());
        return u;
    }
    pub fn byteSize(self: *const CodeUnit) usize {
        return self.budget.used + self.page.len;
    }
    pub fn addFn(self: *CodeUnit, scratch: std.mem.Allocator, code_buf: *std.ArrayList(u8), pending: *std.ArrayList(PendingFn), meta: FnMeta, bytes: []const u8, slots: []const TypeId, yields: []const YieldPoint) !*Fn {
        while ((code_buf.items.len & 15) != 0) try code_buf.append(scratch, 0);
        const off = code_buf.items.len;
        try code_buf.appendSlice(scratch, bytes);
        const a = self.arena.allocator();
        const f = try a.create(Fn);
        f.* = .{ .sig = meta.sig, .code = &.{}, .slots = slots, .captures = meta.captures, .src = try a.dupe(u8, meta.src), .origin = if (meta.origin.len > 0) try a.dupe(u8, meta.origin) else "", .name = if (meta.name.len > 0) try a.dupe(u8, meta.name) else "", .src_line = meta.src_line, .mut_mask = meta.mut_mask, .has_effect = meta.has_effect, .yields = yields, .unit = self };
        try pending.append(scratch, .{ .f = f, .off = off });
        return f;
    }
    pub fn seal(self: *CodeUnit, code_buf: []const u8, pending: []const PendingFn) !void {
        const need = std.mem.alignForward(usize, @max(code_buf.len, 1), mem.PAGE);
        if (self.byteSize() + need > self.budget_max) return error.OutOfMemory;
        self.page = try mem.vmAlloc(need, true);
        @memcpy(self.page[0..code_buf.len], code_buf);
        try mem.vmProtect(self.page, true);
        if (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .riscv64) {
            const ic = struct {
                extern fn __clear_cache(s: [*]u8, e: [*]u8) void;
            };
            ic.__clear_cache(self.page.ptr, self.page.ptr + code_buf.len);
        }
        const fns = try self.arena.allocator().alloc(*Fn, pending.len);
        for (pending, 0..) |p, i| {
            p.f.code = self.page[p.off..if (i + 1 < pending.len) pending[i + 1].off else code_buf.len];
            fns[i] = p.f;
        }
        self.fns = fns;
        _ = self.rt.code_bytes.fetchAdd(self.page.len, .monotonic);
    }
    pub fn deinit(self: *CodeUnit) void {
        if (self.page.len > 0) {
            _ = self.rt.code_bytes.fetchSub(self.page.len, .monotonic);
            mem.vmRelease(self.page);
        }
        self.arena.deinit();
        self.rt.gpa.destroy(self);
    }
};

pub const Fn = struct {
    sig: TypeId,
    code: []const u8,
    slots: []const TypeId,
    captures: []const TypeId,
    src: []const u8,
    origin: []const u8 = "",
    name: []const u8 = "",
    src_line: u32 = 1,
    mut_mask: u32 = 0,
    has_effect: bool = false,
    yields: []const YieldPoint,
    unit: *CodeUnit,
    pub inline fn call(self: *const Fn, ctx: *ExecCtx, slots_ptr: [*]u64) u32 {
        return @as(NativeFn, @ptrCast(@alignCast(self.code.ptr)))(ctx, slots_ptr);
    }
    pub fn yieldIdx(self: *const Fn, off: u32) ?u32 {
        for (self.yields, 0..) |yp, i| if (yp.off == off) return @intCast(i);
        return null;
    }
    pub fn findBySrc(self: *const Fn, s: []const u8) ?*const Fn {
        for (self.unit.fns) |f| if (std.mem.eql(u8, f.src, s)) return f;
        return null;
    }
};

pub const Builder = struct {
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    types: *const ty.Table,
    em: Arch.Emitter,
    slots: std.ArrayList(Slot) = .empty,
    nregs: [2]u8 = .{ 0, 0 },
    stubs: std.ArrayList(Stub) = .empty,
    span_cost: u32 = 0,
    loop_off: usize = 0,
    has_refs: bool = false,
    const Loc = union(enum) { gpr: u8, fp: u8, mem, imm: u64 };
    const Slot = struct { ty: TypeId, loc: Loc };
    const Stub = struct { patch_off: usize, yp: YieldPoint, kind: enum { yield, loop, exit, cont } };

    pub fn init(alloc: std.mem.Allocator, arena: std.mem.Allocator, types: *const ty.Table) Builder {
        return .{ .alloc = alloc, .arena = arena, .types = types, .em = Arch.Emitter.init(alloc) };
    }
    pub fn deinit(self: *Builder) void {
        self.em.deinit();
        self.slots.deinit(self.alloc);
        self.stubs.deinit(self.alloc);
    }
    pub fn slotTy(self: *const Builder, s: u16) TypeId {
        return self.slots.items[s].ty;
    }
    fn dstReg(self: *const Builder, s: u16) u8 {
        return switch (self.slots.items[s].loc) {
            .gpr, .fp => |r| r,
            else => TMP0,
        };
    }
    fn imm31(self: *const Builder, s: u16) ?i32 {
        return switch (self.slots.items[s].loc) {
            .imm => |v| blk: {
                const sv: i64 = @bitCast(v);
                break :blk if (sv >= std.math.minInt(i32) and sv <= std.math.maxInt(i32)) @intCast(sv) else null;
            },
            else => null,
        };
    }
    pub fn isFastBin(self: *const Builder, op: Op, t: TypeId) bool {
        const d = self.types.get(t);
        if (d.kind == .float) return d.bits == 64 and (op == .add or op == .sub or op == .mul or op == .div);
        return d.kind == .int and switch (op) {
            .add, .sub, .mul, .band, .bor, .bxor => true,
            .shl, .shr => d.bits == 64 and !d.signed,
            else => false,
        };
    }
    pub fn isFastCmp(self: *const Builder, op: Op, t: TypeId) bool {
        const d = self.types.get(t);
        return if (d.kind == .float) d.bits == 64 else (d.kind == .int or (op == .eq and (d.kind == .bool or d.kind == .symbol)));
    }
    pub fn allocSlot(self: *Builder, t: TypeId) !u16 {
        if (self.slots.items.len >= MAX_SLOTS) return error.InvalidForm;
        var l: Loc = .mem;
        if (self.types.isRef(t)) self.has_refs = true else {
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
        return @intCast(self.slots.items.len - 1);
    }
    pub fn begin(self: *Builder, nparams: usize) !void {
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
    pub fn flushCost(self: *Builder, extra: u32, kind: @FieldType(Stub, "kind")) !void {
        const cost = self.span_cost + extra;
        self.span_cost = 0;
        if (cost > 0) try self.stubs.append(self.alloc, .{ .patch_off = try self.em.subCredit(cost), .yp = .{ .off = @intCast(self.em.pos()) }, .kind = kind });
    }
    pub fn emitJmp(self: *Builder) !usize {
        return self.em.jmp();
    }
    pub fn patchHere(self: *Builder, off: usize) !void {
        try self.em.patch(off, self.em.pos());
    }
    pub fn emitMov(self: *Builder, dst: u16, src: u16) !void {
        if (dst == src) return;
        if (self.types.isRef(self.slotTy(dst))) return self.emitRtCall(@intFromPtr(&elu.rtOp), elu.packOp(.retain_mov, dst, src, 0), 0, 0, 1, false, std.math.maxInt(u32));
        self.span_cost += 1;
        const fp = self.slotTy(dst) == ty.F64;
        try self.storeVal(fp, dst, try self.loadVal(fp, src, TMP0));
    }
    pub fn emitBin(self: *Builder, op: Op, t: TypeId, a: u16, b: u16) !u16 {
        if (self.span_cost >= 1024) try self.flushCost(0, .yield);
        self.span_cost += 1;
        const dst = try self.allocSlot(t);
        const fp = t == ty.F64;
        const ra = try self.loadVal(fp, a, TMP0);
        const dr = self.dstReg(dst);
        if (fp) try self.em.fpAlu(op, dr, ra, try self.loadVal(true, b, TMP1)) else {
            if (op != .mul) if (self.imm31(b)) |im| try self.em.aluImm(op, dr, ra, im) else try self.em.alu(op, dr, ra, try self.loadVal(false, b, TMP1)) else try self.em.alu(op, dr, ra, try self.loadVal(false, b, TMP1));
            const dd = self.types.get(t);
            if (dd.kind == .int and dd.bits < 64) try self.em.narrow(dr, dd.bits, dd.signed);
        }
        try self.storeVal(fp, dst, dr);
        return dst;
    }
    pub fn emitCmpCond(self: *Builder, op: Op, a: u16, b: u16) !Cond {
        self.span_cost += 1;
        const at = self.slotTy(a);
        if (at == ty.F64) return self.em.fpCmp(try self.loadVal(true, a, TMP0), try self.loadVal(true, b, TMP1), op);
        const uns = self.types.get(at).kind == .int and !self.types.get(at).signed;
        const ra = try self.loadVal(false, a, TMP0);
        return if (self.imm31(b)) |im| self.em.cmpImm(ra, im, op, uns) else self.em.cmp(ra, try self.loadVal(false, b, TMP1), op, uns);
    }
    pub fn emitCmp(self: *Builder, op: Op, a: u16, b: u16) !u16 {
        const cc = try self.emitCmpCond(op, a, b);
        const dst = try self.allocSlot(ty.BOOL);
        try self.em.cset(self.dstReg(dst), cc);
        try self.storeVal(false, dst, self.dstReg(dst));
        return dst;
    }
    pub fn emitFastCmpBr(self: *Builder, op: Op, a: u16, b: u16) !usize {
        const cc = try self.emitCmpCond(op, a, b);
        self.span_cost += 1;
        return self.em.jcc(cc.invert());
    }
    pub fn emitLen(self: *Builder, obj: u16) !u16 {
        self.span_cost += 1;
        const dst = try self.allocSlot(ty.U64);
        try self.em.len32(self.dstReg(dst), try self.loadVal(false, obj, TMP1));
        try self.storeVal(false, dst, self.dstReg(dst));
        return dst;
    }
    pub fn emitFieldGet(self: *Builder, obj: u16, fi: u16, ft: TypeId) !u16 {
        const dst = try self.allocSlot(ft);
        if (self.types.isRef(ft)) {
            try self.emitRtCall(@intFromPtr(&elu.rtOp), elu.packOp(.field_get, dst, obj, fi), 0, 0, 1, false, std.math.maxInt(u32));
            return dst;
        }
        self.span_cost += 1;
        const fp = ft == ty.F64;
        try self.em.mem(false, fp, self.dstReg(dst), try self.loadVal(false, obj, TMP1), fi);
        try self.storeVal(fp, dst, self.dstReg(dst));
        return dst;
    }
    pub fn emitFieldSet(self: *Builder, obj: u16, fi: u16, val: u16) !u16 {
        if (self.types.isRef(self.slotTy(val))) {
            try self.emitRtCall(@intFromPtr(&elu.rtOp), elu.packOp(.field_set, obj, fi, val), 0, 0, 1, false, std.math.maxInt(u32));
            return obj;
        }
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
        if (self.has_refs) {
            try self.emitRtCall(@intFromPtr(&elu.rtOp), elu.packOp(.tail_prep, 0, @intCast(args.len), 0), if (args.len > 0) @intFromPtr((try self.arena.dupe(u16, args)).ptr) else 0, 0, 1, false, std.math.maxInt(u32));
        } else {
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
        }
        try self.flushCost(1, .loop);
        try self.em.patch(try self.em.jmp(), self.loop_off);
    }
    pub fn emitRet(self: *Builder, slot: u16) !void {
        try self.flushCost(1, .yield);
        const fp = self.slotTy(slot) == ty.F64;
        try self.em.retOk(try self.loadVal(fp, slot, TMP0), fp);
    }
    pub fn emitRtCall(self: *Builder, fn_ptr: usize, a: u64, b: u64, c: u64, cost: u32, resumable: bool, ret_slot: u32) !void {
        try self.flushCost(cost, .yield);
        try self.syncRange(true, self.slots.items.len);
        const ex = try self.em.callRt(fn_ptr, a, b, c);
        try self.stubs.append(self.alloc, .{ .patch_off = ex, .yp = .{ .off = @intCast(self.em.pos()), .kind = .call, .ret_slot = ret_slot }, .kind = if (resumable) .cont else .exit });
        try self.syncRange(false, self.slots.items.len);
    }
    pub fn finish(self: *Builder, unit: *CodeUnit, code_buf: *std.ArrayList(u8), pending: *std.ArrayList(CodeUnit.PendingFn), meta: FnMeta) !*Fn {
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
        try ypts.append(self.arena, .{ .off = 0, .kind = .entry });
        for (self.stubs.items) |st| switch (st.kind) {
            .exit => try self.em.patch(st.patch_off, exit_off),
            .cont => {
                try ypts.append(self.arena, st.yp);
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
                try ypts.append(self.arena, .{ .off = target, .kind = .fuel });
                try self.em.patch(st.patch_off, self.em.pos());
                try self.syncRange(true, self.slots.items.len);
                try self.em.retYield(target);
            },
        };
        const stys = try self.arena.alloc(TypeId, self.slots.items.len);
        for (self.slots.items, 0..) |sl, i| stys[i] = sl.ty;
        return unit.addFn(self.alloc, code_buf, pending, meta, self.em.buf.items, stys, ypts.items);
    }
};
