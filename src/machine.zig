const std = @import("std");
const builtin = @import("builtin");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const emit = @import("emit.zig");
const heap = @import("heap.zig");

const TypeId = ty.TypeId;
const Fn = emit.Fn;
pub const MAX_FRAME_DEPTH: usize = 1024;
pub const MAX_HANDLES: usize = 256;
pub const NONE_SLOT: u32 = std.math.maxInt(u32);

pub const Value = struct { ty: TypeId, bits: u64 = 0 };
pub const Allowance = struct { fuel: u64 = 1_000_000_000, bytes: u64 = 64 * 1024 * 1024 };
pub const YieldInfo = struct { host_id: u32, args: []const Value };
pub const FailInfo = struct { reason: []const u8 };
pub const Frame = struct { func: *Fn, closure: u64 = 0, resume_off: u32 = 0, slots_off: u32 = 0, ret_slot: u32 = NONE_SLOT };
pub const HostFn = *const fn (ctx: *anyopaque, m: *Machine, args: []const Value) anyerror!Value;
pub const HostEntry = struct { name: []const u8, sig: TypeId, func: HostFn, ctx: *anyopaque, is_async: bool = false };
pub const State = union(enum) { ready, yield: YieldInfo, done: Value, failed: FailInfo };
pub const HostResource = struct { ptr: *anyopaque, close_fn: *const fn (*anyopaque) void, tag: u8 };
const YieldBuf = struct { args: std.ArrayList(Value) = .empty, ret_slot: u32 = NONE_SLOT };
pub const HandleSlot = struct { gen: u32 = 1, kind: union(enum) { empty, child: *Machine, host: HostResource } = .empty };

pub const Machine = struct {
    rt: *elu.Runtime,
    arena: heap.Arena,
    frames: std.ArrayList(Frame) = .empty,
    slots: std.ArrayList(u64) = .empty,
    temp_roots: std.ArrayList(heap.Root) = .empty,
    owned_units: std.ArrayList(*emit.CodeUnit) = .empty,
    handles: std.ArrayList(HandleSlot) = .empty,
    pending: YieldBuf = .{},
    allowance: Allowance,
    budget_used: usize = 0,
    meta_used: usize = 0,
    fuel_used: u64 = 0,
    state: State = .ready,
    grants: u64 = std.math.maxInt(u64),
    stress_gc: bool = false,
    cur_ctx: ?*emit.ExecCtx = null,
    slice_start: u64 = 0,
    quantum_left: u64 = 0,
    entry_unit: ?*emit.CodeUnit = null,

    const vtable: std.mem.Allocator.VTable = .{ .alloc = bAlloc, .resize = bResize, .remap = std.mem.Allocator.noRemap, .free = bFree };
    fn bAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        if (self.memUsed() + len > self.allowance.bytes) return null;
        const p = self.rt.gpa.rawAlloc(len, alignment, ra) orelse return null;
        self.budget_used += len;
        return p;
    }
    fn bResize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len and self.memUsed() + (new_len - mem.len) > self.allowance.bytes) return false;
        if (!self.rt.gpa.rawResize(mem, alignment, new_len, ra)) return false;
        self.budget_used = self.budget_used + new_len - mem.len;
        return true;
    }
    fn bFree(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Machine = @ptrCast(@alignCast(ctx));
        self.rt.gpa.rawFree(mem, alignment, ra);
        self.budget_used -|= mem.len;
    }
    pub fn allocator(self: *Machine) std.mem.Allocator {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }
    pub fn memUsed(self: *const Machine) u64 {
        return @as(u64, self.budget_used) + self.arena.committed + self.meta_used;
    }
    pub fn availHeapBudget(self: *const Machine) u64 {
        return self.allowance.bytes -| (@as(u64, self.budget_used) + self.meta_used);
    }
    pub const MetaTx = struct {
        m: *Machine,
        mark: elu.MetaMark,
        before_meta: usize,
        prev_used: u64,
        committed: bool = false,
        pub fn charge(self: *MetaTx) !void {
            const add = self.m.rt.types.meta_bytes -| self.before_meta;
            if (self.m.memUsed() + add > self.m.allowance.bytes) return error.MemoryExhausted;
            self.m.meta_used += add;
            self.before_meta = self.m.rt.types.meta_bytes;
        }
        pub fn commit(self: *MetaTx) !void {
            try self.charge();
            self.committed = true;
            std.debug.assert(self.m.memUsed() <= self.m.allowance.bytes);
        }
        pub fn rollback(self: *MetaTx) void {
            if (self.committed) return;
            self.m.rt.rollback(self.mark);
            self.m.meta_used = self.prev_used;
        }
    };
    pub fn beginMetaTx(self: *Machine) MetaTx {
        return .{ .m = self, .mark = self.rt.mark(), .before_meta = self.rt.types.meta_bytes, .prev_used = self.meta_used };
    }

    pub fn initEmpty(rt: *elu.Runtime, allowance: Allowance, grants: u64) !*Machine {
        if (allowance.bytes < heap.PAGE + heap.Arena.validBytes(heap.PAGE)) return error.MemoryExhausted;
        const m = try rt.gpa.create(Machine);
        errdefer rt.gpa.destroy(m);
        m.* = .{ .rt = rt, .arena = .{ .base = &.{} }, .allowance = allowance, .grants = grants };
        m.arena = try heap.Arena.reserve(m.allocator(), @intCast(@min(allowance.bytes, 256 * 1024 * 1024)));
        std.debug.assert(m.memUsed() <= m.allowance.bytes);
        return m;
    }
    fn initEntry(rt: *elu.Runtime, entry: *Fn, args: []const Value, allowance: Allowance, grants: u64) !*Machine {
        const m = try initEmpty(rt, allowance, grants);
        errdefer m.close();
        m.entry_unit = entry.unit;
        try m.pushFrame(entry, 0, args, NONE_SLOT);
        return m;
    }
    pub fn create(rt: *elu.Runtime, entry: *Fn, args: []const Value, allowance: Allowance) !*Machine {
        return initEntry(rt, entry, args, allowance, std.math.maxInt(u64));
    }
    fn releaseSlot(self: *Machine, sl: *HandleSlot, bump: bool) void {
        switch (sl.kind) {
            .empty => return,
            .child => |ch| {
                const rem = ch.closeReclaim();
                self.allowance.fuel += rem.fuel;
                self.allowance.bytes += rem.bytes;
            },
            .host => |hr| hr.close_fn(hr.ptr),
        }
        sl.kind = .empty;
        if (bump) sl.gen = if (sl.gen == std.math.maxInt(u32)) 1 else sl.gen + 1;
    }
    fn closeReclaim(self: *Machine) Allowance {
        const alloc = self.allocator();
        const gpa = self.rt.gpa;
        for (self.handles.items) |*slot| self.releaseSlot(slot, false);
        const rem = self.allowance;
        for (self.owned_units.items) |u| {
            self.budget_used -|= u.byteSize();
            u.release();
        }
        self.owned_units.deinit(alloc);
        self.handles.deinit(alloc);
        self.temp_roots.deinit(alloc);
        self.frames.deinit(alloc);
        self.slots.deinit(alloc);
        self.pending.args.deinit(alloc);
        self.arena.deinit(alloc);
        gpa.destroy(self);
        return rem;
    }
    pub fn close(self: *Machine) void {
        _ = self.closeReclaim();
    }
    pub fn retainUnit(self: *Machine, u: *emit.CodeUnit) !void {
        for (self.owned_units.items) |eu| if (eu == u) return;
        self.owned_units.ensureUnusedCapacity(self.allocator(), 1) catch return error.MemoryExhausted;
        const sz = u.byteSize();
        if (self.memUsed() + sz > self.allowance.bytes) return error.MemoryExhausted;
        self.owned_units.appendAssumeCapacity(u);
        u.retain();
        self.budget_used += sz;
        std.debug.assert(self.memUsed() <= self.allowance.bytes);
    }
    pub fn pushRoot(self: *Machine, slot: *u64, t: TypeId) !usize {
        const mark = self.temp_roots.items.len;
        if (self.rt.types.isRef(t)) try self.temp_roots.append(self.allocator(), .{ .slot = slot, .ty = t });
        return mark;
    }
    pub fn popRoots(self: *Machine, mark: usize) void {
        self.temp_roots.items.len = mark;
    }
    pub fn validateValue(self: *const Machine, val: Value, expected: TypeId) !void {
        const types = &self.rt.types;
        if (val.ty >= types.descs.items.len or expected >= types.descs.items.len or val.ty != expected) return error.TypeMismatch;
        const d = types.descs.items[expected];
        if (d.kind == .symbol) return if (val.bits < self.rt.symbols.items.len) {} else error.InvalidReference;
        if (!types.isRef(expected)) return if (ty.normScalar(d, val.bits) == val.bits) {} else error.InvalidCast;
        if (val.bits == 0) return if (d.kind == .opt) {} else error.InvalidReference;
        if (d.kind == .fn_type) if (elu.hostId(val.bits)) |hid| return if (hid < self.rt.hosts.items.len and self.rt.hosts.items[hid].sig == expected) {} else error.InvalidReference;
        if (!self.arena.isValidObj(val.bits)) return error.InvalidReference;
        if (!types.objMatches(expected, heap.Arena.hdr(val.bits).ty)) return error.TypeMismatch;
    }
    pub fn topFrame(self: *Machine) *Frame {
        return &self.frames.items[self.frames.items.len - 1];
    }
    pub fn pushFrame(self: *Machine, f: *Fn, closure: u64, args: []const Value, ret_slot: u32) !void {
        if (f.unit.rt != self.rt) return error.InvalidReference;
        const fd = self.rt.types.descs.items[f.sig];
        if (args.len != fd.fields.len) return error.ArityMismatch;
        for (args, fd.fields) |a, pf| try self.validateValue(a, pf.ty);
        if (self.frames.items.len >= MAX_FRAME_DEPTH) return error.StackOverflow;
        try self.retainUnit(f.unit);
        const off: u32 = @intCast(self.slots.items.len);
        self.slots.resize(self.allocator(), off + f.slots.len) catch return error.MemoryExhausted;
        @memset(self.slots.items[off..], 0);
        for (args, 0..) |a, i| self.slots.items[off + i] = a.bits;
        self.frames.append(self.allocator(), .{ .func = f, .closure = closure, .slots_off = off, .ret_slot = ret_slot }) catch {
            self.slots.items.len = off;
            return error.MemoryExhausted;
        };
    }
    pub fn resetAndPush(self: *Machine, f: *Fn, closure: u64, args: []const Value) !void {
        std.debug.assert(self.cur_ctx == null);
        self.state = .ready;
        self.frames.items.len = 0;
        self.slots.items.len = 0;
        self.pending.args.clearRetainingCapacity();
        self.pending.ret_slot = NONE_SLOT;
        try self.pushFrame(f, closure, args, NONE_SLOT);
    }
    fn finishFrame(self: *Machine, val: Value) bool {
        const popped = self.frames.pop().?;
        self.slots.items.len = popped.slots_off;
        if (popped.ret_slot != NONE_SLOT and self.frames.items.len > 0) {
            self.slots.items[popped.ret_slot] = val.bits;
            self.state = .ready;
            return false;
        }
        self.state = .{ .done = val };
        return true;
    }
    pub fn settleSlice(self: *Machine) bool {
        const ctx = self.cur_ctx orelse return false;
        const spent = if (ctx.credit >= 0) self.slice_start -| @as(u64, @intCast(ctx.credit)) else self.slice_start +| @as(u64, @intCast(-ctx.credit));
        const take = @min(self.allowance.fuel, spent);
        self.allowance.fuel -= take;
        self.fuel_used += take;
        self.quantum_left -|= spent;
        const rem: u64 = @min(@min(self.quantum_left, self.allowance.fuel), @as(u64, std.math.maxInt(i64) / 2));
        ctx.credit = @intCast(rem);
        self.slice_start = rem;
        return spent > take;
    }
    pub fn trimSlice(self: *Machine, used: u64) void {
        self.quantum_left -|= used;
        if (self.cur_ctx) |ctx| {
            const rem: u64 = @min(@min(self.quantum_left, self.allowance.fuel), @as(u64, std.math.maxInt(i64) / 2));
            ctx.credit = @intCast(rem);
            self.slice_start = rem;
        }
    }
    pub fn chargeFuel(self: *Machine, cost: u64) !void {
        if (cost == 0) return;
        if (self.settleSlice()) return error.FuelExhausted;
        if (cost > self.allowance.fuel) return error.FuelExhausted;
        self.allowance.fuel -= cost;
        self.fuel_used += cost;
        self.trimSlice(cost);
    }
    pub fn allocObj(self: *Machine, obj_ty: TypeId, length: u32, payload_bytes: usize) !*heap.ObjHeader {
        const ext = std.mem.alignForward(usize, heap.UNIT + payload_bytes, heap.UNIT);
        if (self.stress_gc or self.arena.cursor + ext > self.arena.next_gc or self.arena.cursor + ext > self.availHeapBudget()) try self.collect();
        const h = self.arena.allocate(self.allocator(), obj_ty, length, payload_bytes, self.availHeapBudget()) catch return error.MemoryExhausted;
        std.debug.assert(self.memUsed() <= self.allowance.bytes);
        return h;
    }
    pub fn allocBytes(self: *Machine, str_ty: TypeId, bytes: []const u8) !u64 {
        if (str_ty == ty.TEXT and !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        var tmp: ?[]u8 = null;
        defer if (tmp) |t| self.allocator().free(t);
        const src = if (bytes.len > 0 and self.arena.contains(@intFromPtr(bytes.ptr))) blk: {
            tmp = self.allocator().dupe(u8, bytes) catch return error.MemoryExhausted;
            break :blk tmp.?;
        } else bytes;
        const h = try self.allocObj(str_ty, @intCast(src.len), src.len);
        @memcpy(heap.Arena.payload(h)[0..src.len], src);
        return @intFromPtr(h);
    }
    pub fn allocBox(self: *Machine, obj_ty: TypeId, length: u32, inner_ty: TypeId, val: u64) !u64 {
        var v = val;
        const rm = try self.pushRoot(&v, inner_ty);
        defer self.popRoots(rm);
        const p = @intFromPtr(try self.allocObj(obj_ty, length, 8));
        heap.Arena.slots(p)[0] = v;
        return p;
    }
    pub fn allocClosure(self: *Machine, f: *Fn, caps: []const u64) !u64 {
        f.unit.retain();
        defer f.unit.release();
        var buf: [emit.MAX_ARITY]u64 = undefined;
        const rm = self.temp_roots.items.len;
        defer self.popRoots(rm);
        for (caps, 0..) |v, i| {
            buf[i] = v;
            _ = try self.pushRoot(&buf[i], f.captures[i]);
        }
        var p = @intFromPtr(try self.allocObj(f.sig, @intCast(caps.len), (1 + caps.len) * 8));
        const sl = heap.Arena.slots(p);
        sl[0] = @intFromPtr(f);
        @memcpy(sl[1 .. 1 + caps.len], buf[0..caps.len]);
        _ = try self.pushRoot(&p, f.sig);
        try self.retainUnit(f.unit);
        return p;
    }
    pub fn collect(self: *Machine) !void {
        try self.chargeFuel(1 + self.arena.cursor / 512);
        const scratch = self.allocator();
        var rlist: std.ArrayList(heap.Root) = .empty;
        defer rlist.deinit(scratch);
        for (self.frames.items, 0..) |*fr, fi| {
            if (builtin.mode == .debug and fr.resume_off != 0 and (fi + 1 < self.frames.items.len or self.cur_ctx == null)) {
                if (fr.func.yieldIdx(fr.resume_off)) |yi| {
                    const mask = fr.func.yields[yi].live_refs;
                    const child_ret = if (fi + 1 < self.frames.items.len) self.frames.items[fi + 1].ret_slot else NONE_SLOT;
                    for (fr.func.slots, 0..) |st, si| {
                        const bit = si < 256 and (mask & (@as(u256, 1) << @intCast(si))) != 0;
                        if (bit) std.debug.assert(self.rt.types.isRef(st));
                        if (self.stress_gc and self.rt.types.isRef(st) and si < 256 and !bit and fr.slots_off + si != child_ret) {
                            self.slots.items[fr.slots_off + si] = 0;
                        }
                    }
                }
            }
            if (fr.closure != 0) try rlist.append(scratch, .{ .slot = &fr.closure, .ty = fr.func.sig });
            for (fr.func.slots, 0..) |st, si| if (self.rt.types.isRef(st)) try rlist.append(scratch, .{ .slot = &self.slots.items[fr.slots_off + si], .ty = st });
        }
        for (self.pending.args.items) |*pa| if (self.rt.types.isRef(pa.ty)) try rlist.append(scratch, .{ .slot = &pa.bits, .ty = pa.ty });
        try rlist.appendSlice(scratch, self.temp_roots.items);
        if (self.state == .done and self.rt.types.isRef(self.state.done.ty)) try rlist.append(scratch, .{ .slot = &self.state.done.bits, .ty = self.state.done.ty });
        try self.arena.collect(scratch, &self.rt.types, rlist.items, self.availHeapBudget());
        var i: usize = 0;
        while (i < self.owned_units.items.len) {
            const u = self.owned_units.items[i];
            var alive = self.entry_unit == u;
            if (!alive) for (self.frames.items) |fr| if (fr.func.unit == u) {
                alive = true;
                break;
            };
            if (!alive) {
                var off: usize = 0;
                while (off < self.arena.cursor) : (off += self.arena.objAt(off).extent) {
                    const h = self.arena.objAt(off);
                    if (self.rt.types.descs.items[h.ty].kind == .fn_type and @as(*const Fn, @ptrFromInt(heap.Arena.slots(@intFromPtr(h))[0])).unit == u) {
                        alive = true;
                        break;
                    }
                }
            }
            if (alive) i += 1 else {
                _ = self.owned_units.swapRemove(i);
                self.budget_used -|= u.byteSize();
                u.release();
            }
        }
    }
    pub fn fail(self: *Machine, reason: []const u8) State {
        self.state = .{ .failed = .{ .reason = reason } };
        return self.state;
    }
    pub fn formatStackTrace(self: *const Machine, w: *std.Io.Writer) !void {
        var i = self.frames.items.len;
        while (i > 0) {
            i -= 1;
            const f = self.frames.items[i].func;
            const orig = if (f.origin.len > 0) f.origin else "<main>";
            const nm = if (f.name.len > 0) f.name else "<entry>";
            try w.print("  at {s}:{d} in {s}\n", .{ orig, f.src_line, nm });
        }
    }
    pub fn invoke(self: *Machine, ctx: *emit.ExecCtx, callee: u64, args: []const Value, ret_slot: u32, is_tail: bool) !u32 {
        if (elu.hostId(callee)) |hid| {
            if (hid >= self.rt.hosts.items.len or hid >= 64 or (self.grants & (@as(u64, 1) << @intCast(hid))) == 0) return error.AuthorityDenied;
            const h = self.rt.hosts.items[hid];
            const hd = self.rt.types.descs.items[h.sig];
            if (args.len != hd.fields.len) return error.ArityMismatch;
            self.pending.args.clearRetainingCapacity();
            self.pending.args.appendSlice(self.allocator(), args) catch return error.MemoryExhausted;
            if (h.is_async) {
                self.pending.ret_slot = ret_slot;
                self.state = .{ .yield = .{ .host_id = hid, .args = self.pending.args.items } };
                return 2;
            }
            defer self.pending.args.clearRetainingCapacity();
            const res = try h.func(h.ctx, self, self.pending.args.items);
            try self.validateValue(res, hd.inner);
            if (ret_slot == NONE_SLOT) {
                self.state = .{ .done = res };
                return 2;
            }
            self.slots.items[ret_slot] = res.bits;
            if (is_tail) ctx.resume_off = 0;
            return if (is_tail) 3 else 0;
        }
        if (!self.arena.isValidObj(callee) or self.rt.types.descs.items[heap.Arena.hdr(callee).ty].kind != .fn_type) return error.InvalidReference;
        var cl = callee;
        const rm = try self.pushRoot(&cl, heap.Arena.hdr(callee).ty);
        defer self.popRoots(rm);
        try self.pushFrame(@ptrFromInt(heap.Arena.slots(cl)[0]), cl, args, ret_slot);
        return 3;
    }
    pub fn advance(self: *Machine, quantum: u64, reply: ?Value) !State {
        switch (self.state) {
            .done, .failed => return self.state,
            .yield => |req| {
                const val = reply orelse return self.state;
                try self.validateValue(val, self.rt.types.descs.items[self.rt.hosts.items[req.host_id].sig].inner);
                self.pending.args.clearRetainingCapacity();
                if (self.pending.ret_slot == NONE_SLOT) {
                    self.state = .{ .done = val };
                    return self.state;
                }
                self.slots.items[self.pending.ret_slot] = val.bits;
                self.state = .ready;
            },
            .ready => {},
        }
        self.quantum_left = quantum;
        while (self.frames.items.len > 0 and self.quantum_left > 0) {
            const fr = self.topFrame();
            const ret_ty = self.rt.types.descs.items[fr.func.sig].inner;
            const ic: u64 = @min(@min(self.allowance.fuel, self.quantum_left), @as(u64, std.math.maxInt(i64) / 2));
            self.slice_start = ic;
            var ctx: emit.ExecCtx = .{ .credit = @intCast(ic), .resume_ptr = if (fr.resume_off == 0) 0 else @intFromPtr(fr.func.code.ptr) + fr.resume_off, .machine = @ptrCast(self) };
            self.cur_ctx = &ctx;
            const st = fr.func.call(&ctx, self.slots.items[fr.slots_off..].ptr);
            const over = self.settleSlice();
            self.cur_ctx = null;
            if (over) return self.fail("fuel exhausted");
            switch (st) {
                0 => if (self.finishFrame(.{ .ty = ret_ty, .bits = ctx.result })) return self.state,
                1 => {
                    self.topFrame().resume_off = @intCast(ctx.resume_off);
                    return if (self.allowance.fuel == 0) self.fail("fuel exhausted") else .ready;
                },
                2 => {
                    if (ctx.resume_off != 0 and self.frames.items.len > 0) self.topFrame().resume_off = @intCast(ctx.resume_off);
                    return self.state;
                },
                3 => if (ctx.resume_off != 0 and self.frames.items.len >= 2) {
                    self.frames.items[self.frames.items.len - 2].resume_off = @intCast(ctx.resume_off);
                },
                else => return self.fail("invalid native status"),
            }
        }
        return self.state;
    }

    fn allocSlot(self: *Machine, kind: @FieldType(HandleSlot, "kind")) !u64 {
        const idx = for (self.handles.items, 0..) |sl, i| {
            if (sl.kind == .empty) break i;
        } else blk: {
            if (self.handles.items.len >= MAX_HANDLES) return error.InsufficientAllowance;
            try self.handles.append(self.allocator(), .{});
            break :blk self.handles.items.len - 1;
        };
        self.handles.items[idx].kind = kind;
        return (@as(u64, self.handles.items[idx].gen) << 16) | @as(u64, @intCast(idx + 1));
    }
    fn lookupSlot(self: *Machine, hid: u64) ?*HandleSlot {
        const raw = hid & 0xffff;
        if (raw == 0 or raw > self.handles.items.len) return null;
        const sl = &self.handles.items[@intCast(raw - 1)];
        return if (sl.gen == (hid >> 16)) sl else null;
    }
    pub fn attachChild(self: *Machine, ch: *Machine) !u64 {
        return self.attachChildTree(ch, ch.allowance.fuel, ch.allowance.bytes);
    }
    pub fn attachChildTree(self: *Machine, ch: *Machine, total_fuel: u64, total_bytes: u64) !u64 {
        if (self.settleSlice()) return error.FuelExhausted;
        self.handles.ensureUnusedCapacity(self.allocator(), 1) catch return error.MemoryExhausted;
        if (total_fuel > self.allowance.fuel or self.memUsed() +| total_bytes > self.allowance.bytes) return error.InsufficientAllowance;
        const id = try self.allocSlot(.{ .child = ch });
        self.allowance.fuel -= total_fuel;
        self.allowance.bytes -= total_bytes;
        if (self.cur_ctx) |ctx| {
            const rem: u64 = @min(self.slice_start, self.allowance.fuel);
            ctx.credit = @intCast(rem);
            self.slice_start = rem;
        }
        return id;
    }
    pub fn spawnChild(self: *Machine, entry: *Fn, args: []const Value, sub: Allowance, grants: u64) !u64 {
        const ch = try initEntry(self.rt, entry, args, sub, grants & self.grants);
        errdefer ch.close();
        return self.attachChild(ch);
    }
    pub fn getChild(self: *Machine, cid: u64) ?*Machine {
        const sl = self.lookupSlot(cid) orelse return null;
        return if (sl.kind == .child) sl.kind.child else null;
    }
    pub fn reclaimHandle(self: *Machine, hid: u64) void {
        if (self.lookupSlot(hid)) |sl| self.releaseSlot(sl, true);
    }
    pub fn allocHostHandle(self: *Machine, res: HostResource) !u64 {
        return self.allocSlot(.{ .host = res });
    }
    pub fn getHostHandle(self: *Machine, hid: u64, tag: ?u8) !*anyopaque {
        const sl = self.lookupSlot(hid) orelse return error.InvalidHandle;
        if (sl.kind != .host or (tag != null and sl.kind.host.tag != tag.?)) return error.InvalidHandle;
        return sl.kind.host.ptr;
    }
};
