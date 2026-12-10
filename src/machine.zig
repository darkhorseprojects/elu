const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const mem = @import("mem.zig");
const emit = @import("emit.zig");
const compile_mod = @import("compile.zig");

const TypeId = ty.TypeId;
const Pool = mem.Pool;
const Fn = emit.Fn;
const CodeUnit = emit.CodeUnit;
const Value = elu.Value;
const Grants = elu.Grants;
const NONE_SLOT = elu.NONE_SLOT;

pub const Allowance = struct { fuel: u64 = 10_000_000, bytes: u64 = 16 * 1024 * 1024 };
pub const HostResource = struct { ptr: *anyopaque, close_fn: *const fn (*anyopaque) callconv(.c) void, tag: u8 = 0 };
pub const SpawnOpts = struct { compile: compile_mod.CompileOpts = .{}, allowance: Allowance = .{}, args: []const Value = &.{} };
pub const State = union(enum) { ready, done: Value, yield: struct { host_id: u32, args: []const Value, ret_slot: u32 }, failed: struct { reason: []const u8 } };
pub const Frame = struct { func: *const Fn, closure: u64 = 0, slots_off: u32 = 0, resume_off: u32 = 0, ret_slot: u32 = NONE_SLOT, own_closure: bool = false };
pub const HandleSlot = struct { gen: u48 = 1, kind: union(enum) { empty, child: *Machine, host: HostResource } = .empty };

pub const RunSlice = struct {
    ctx: emit.ExecCtx,
    slice_start: u64,
    quantum_left: u64,
    pub fn sync(self: *RunSlice, fuel: u64) void {
        const g = @min(@min(fuel, self.quantum_left), @as(u64, std.math.maxInt(i64)));
        self.ctx.credit = @intCast(g);
        self.slice_start = g;
    }
};

pub const Machine = struct {
    rt: *elu.Runtime,
    budget: mem.BudgetAlloc,
    pool: Pool,
    frames: std.ArrayList(Frame) = .empty,
    slots: std.ArrayList(u64) = .empty,
    owned_units: std.ArrayList(*CodeUnit) = .empty,
    handles: std.ArrayList(HandleSlot) = .empty,
    yield_args: std.ArrayList(Value) = .empty,
    ext_refs: std.ArrayList(u64) = .empty,
    allowance: Allowance,
    fuel: u64,
    meta_used: usize = 0,
    state: State = .ready,
    grants: Grants = elu.ALL_GRANTS,
    cur_slice: ?*RunSlice = null,
    shared_pool: ?*Pool = null,
    par_depth: u8 = 0,

    pub fn availBytes(p: *anyopaque) u64 {
        const self: *const Machine = @ptrCast(@alignCast(p));
        return self.allowance.bytes -| self.memUsed();
    }
    pub fn allocator(self: *Machine) std.mem.Allocator {
        return self.budget.allocator();
    }
    pub fn activePool(self: *Machine) *Pool {
        return self.shared_pool orelse &self.pool;
    }
    pub fn memUsed(self: *const Machine) u64 {
        return @as(u64, self.budget.used) + (self.shared_pool orelse &self.pool).used.load(.acquire) + self.meta_used;
    }
    pub fn availHeapBudget(self: *const Machine) u64 {
        return self.allowance.bytes -| (@as(u64, self.budget.used) + self.meta_used);
    }

    pub const MetaTx = struct {
        m: *Machine,
        mark: elu.MetaMark,
        before_meta: usize,
        prev_used: usize,
        committed: bool = false,
        pub fn charge(self: *MetaTx) !void {
            const add = self.m.rt.types.meta_bytes -| self.before_meta;
            if (self.m.memUsed() + add > self.m.allowance.bytes) return error.MemoryExhausted;
            self.m.meta_used += add;
            self.before_meta = self.m.rt.types.meta_bytes;
        }
        pub fn commit(self: *MetaTx) !void {
            try self.charge();
            _ = self.m.rt.meta_gen.fetchAdd(1, .acq_rel);
            self.committed = true;
        }
        pub fn rollback(self: *MetaTx) void {
            if (self.committed) return;
            self.m.rt.rollbackLocked(self.mark);
            self.m.meta_used = self.prev_used;
        }
    };
    pub fn beginMetaTx(self: *Machine) MetaTx {
        return .{ .m = self, .mark = self.rt.mark(), .before_meta = self.rt.types.meta_bytes, .prev_used = self.meta_used };
    }

    pub fn init(rt: *elu.Runtime, allowance: Allowance, grants: Grants) !*Machine {
        if (allowance.bytes < 256) return error.MemoryExhausted;
        const m = try rt.gpa.create(Machine);
        m.* = .{ .rt = rt, .budget = .{ .backing = rt.gpa, .ctx = @ptrCast(m), .avail_fn = availBytes }, .pool = .{ .gpa = rt.gpa }, .allowance = allowance, .fuel = allowance.fuel, .grants = grants };
        return m;
    }
    pub fn compileAndOwn(self: *Machine, src: []const u8, opts: compile_mod.CompileOpts) !*Fn {
        var c_opts = opts;
        c_opts.max_bytes = @intCast(self.allowance.bytes -| self.memUsed());
        const f = compile_mod.compile(self.rt, self.rt.gpa, src, c_opts) catch |e| return if (e == error.OutOfMemory) error.MemoryExhausted else e;
        errdefer f.unit.deinit();
        try self.ownUnit(f.unit);
        return f;
    }
    pub fn open(rt: *elu.Runtime, src: []const u8, opts: SpawnOpts) !*Machine {
        const m = try Machine.init(rt, opts.allowance, opts.compile.grants);
        errdefer m.close();
        try m.eval(src, opts.compile, opts.args);
        return m;
    }
    pub fn ownUnit(self: *Machine, unit: *CodeUnit) !void {
        const sz = unit.byteSize();
        if (self.memUsed() + sz > self.allowance.bytes) return error.MemoryExhausted;
        self.owned_units.append(self.allocator(), unit) catch return error.MemoryExhausted;
        self.budget.used += sz;
    }
    pub fn writeSlot(self: *Machine, idx: usize, t: TypeId, bits: u64) void {
        if (self.slots.items[idx] != 0 and self.rt.types.isRef(t)) self.activePool().release(&self.rt.types, self.slots.items[idx]);
        self.slots.items[idx] = bits;
    }
    fn clearDone(self: *Machine) void {
        if (self.state == .done and self.rt.types.isRef(self.state.done.ty)) self.activePool().release(&self.rt.types, self.state.done.bits);
    }
    fn clearYieldArgs(self: *Machine) void {
        const p = self.activePool();
        for (self.yield_args.items) |ya| if (self.rt.types.isRef(ya.ty)) p.release(&self.rt.types, ya.bits);
        self.yield_args.clearRetainingCapacity();
    }
    fn releaseSlot(self: *Machine, sl: *HandleSlot, reclaim: bool) void {
        switch (sl.kind) {
            .empty => {},
            .child => |ch| {
                if (reclaim) {
                    self.allowance.bytes += ch.allowance.bytes;
                    self.fuel += ch.fuel;
                }
                ch.close();
            },
            .host => |hr| hr.close_fn(hr.ptr),
        }
        sl.kind = .empty;
        sl.gen +%= 1;
        if (sl.gen == 0) sl.gen = 1;
    }
    pub fn releaseFrame(self: *Machine, fr: Frame) void {
        const p = self.activePool();
        const types = &self.rt.types;
        for (fr.func.slots, 0..) |st, i| if (types.isRef(st) and self.slots.items[fr.slots_off + i] != 0) p.release(types, self.slots.items[fr.slots_off + i]);
        if (fr.own_closure) p.release(types, fr.closure);
    }
    pub fn unwindFrames(self: *Machine) void {
        while (self.frames.pop()) |fr| {
            self.releaseFrame(fr);
            self.slots.items.len = fr.slots_off;
        }
    }
    pub fn deinit(self: *Machine) void {
        const p = self.activePool();
        for (self.handles.items) |*sl| self.releaseSlot(sl, false);
        self.unwindFrames();
        self.clearYieldArgs();
        for (self.ext_refs.items) |eb| p.release(&self.rt.types, eb);
        self.clearDone();
        self.handles.deinit(self.allocator());
        self.frames.deinit(self.allocator());
        self.slots.deinit(self.allocator());
        self.yield_args.deinit(self.allocator());
        self.ext_refs.deinit(self.allocator());
        for (self.owned_units.items) |u| {
            self.budget.used -|= u.byteSize();
            u.deinit();
        }
        self.owned_units.deinit(self.allocator());
        std.debug.assert(self.shared_pool != null or self.pool.used.load(.acquire) == 0);
    }
    pub fn close(self: *Machine) void {
        self.deinit();
        self.rt.gpa.destroy(self);
    }
    pub inline fn topFrame(self: *Machine) *Frame {
        return &self.frames.items[self.frames.items.len - 1];
    }
    pub fn quantumLeft(self: *const Machine) u64 {
        return if (self.cur_slice) |sl| sl.quantum_left else self.fuel;
    }

    pub fn settleSlice(self: *Machine) bool {
        const sl = self.cur_slice orelse return false;
        const spent: u64 = if (sl.ctx.credit < 0) sl.slice_start + @as(u64, @intCast(-sl.ctx.credit)) else sl.slice_start -| @as(u64, @intCast(sl.ctx.credit));
        sl.slice_start = 0;
        sl.ctx.credit = 0;
        if (spent == 0) return false;
        const actual = @min(spent, self.fuel);
        self.fuel -= actual;
        sl.quantum_left -|= spent;
        return spent > actual;
    }
    pub fn chargeFuel(self: *Machine, cost: u64) !void {
        if (self.settleSlice()) return error.FuelExhausted;
        if (cost > self.fuel) return error.FuelExhausted;
        self.fuel -= cost;
        if (self.cur_slice) |sl| {
            sl.quantum_left -|= cost;
            sl.sync(self.fuel);
        }
    }
    pub fn validateValue(self: *const Machine, val: Value, expected: TypeId) !void {
        const types = &self.rt.types;
        if (expected >= types.count()) return error.InvalidType;
        if (val.ty != expected) return error.TypeMismatch;
        const d = types.get(expected);
        if (!types.isRef(expected)) return if (ty.normScalar(d, val.bits) == val.bits) {} else error.InvalidCast;
        if (d.kind == .opt and val.bits == 0) return;
        if (d.kind == .fn_type and elu.hostId(val.bits) != null) return if (elu.hostId(val.bits).? < self.rt.hosts.items.len) {} else error.InvalidReference;
        if (!Pool.isLive(val.bits)) return error.InvalidReference;
        const h = Pool.hdr(val.bits);
        if (!types.objMatches(expected, h.ty)) return error.TypeMismatch;
        if (d.kind == .@"union") {
            if (h.length >= d.fields.len) return error.InvalidReference;
            const pt = d.fields[h.length].ty;
            try self.validateValue(.{ .ty = pt, .bits = Pool.slots(val.bits)[0] }, pt);
        }
    }
    pub fn pushFrame(self: *Machine, f: *const Fn, closure: u64, args: []const Value, ret_slot: u32) !void {
        if (f.unit.rt != self.rt) return error.InvalidReference;
        if (self.frames.items.len >= 4096) return error.StackOverflow;
        const sig = self.rt.types.get(f.sig);
        if (args.len != sig.fields.len) return error.ArityMismatch;
        const off: u32 = @intCast(self.slots.items.len);
        self.slots.appendNTimes(self.allocator(), 0, f.slots.len) catch return error.MemoryExhausted;
        errdefer {
            for (sig.fields, 0..) |pf, j| if (self.rt.types.isRef(pf.ty)) self.activePool().release(&self.rt.types, self.slots.items[off + j]);
            self.slots.items.len = off;
        }
        for (args, sig.fields, 0..) |a, pf, i| {
            try self.validateValue(a, pf.ty);
            if (self.rt.types.isRef(pf.ty)) Pool.retain(a.bits);
            self.slots.items[off + i] = a.bits;
        }
        const own = closure != 0 and (self.frames.items.len == 0 or self.topFrame().closure != closure);
        if (own) Pool.retain(closure);
        errdefer if (own) self.activePool().release(&self.rt.types, closure);
        self.frames.append(self.allocator(), .{ .func = f, .closure = closure, .slots_off = off, .ret_slot = ret_slot, .own_closure = own }) catch return error.MemoryExhausted;
    }
    pub fn finishFrame(self: *Machine, ret_val: Value) bool {
        const fr = self.frames.pop().?;
        if (self.rt.types.isRef(ret_val.ty)) Pool.retain(ret_val.bits);
        self.releaseFrame(fr);
        self.slots.items.len = fr.slots_off;
        if (fr.ret_slot == NONE_SLOT) {
            self.clearDone();
            self.state = .{ .done = ret_val };
            return true;
        }
        self.writeSlot(fr.ret_slot, ret_val.ty, ret_val.bits);
        return false;
    }
    pub fn allocObj(self: *Machine, obj_ty: TypeId, length: u32, payload_bytes: usize) !*mem.ObjHeader {
        try self.chargeFuel(1 + payload_bytes / 64);
        return self.activePool().alloc(obj_ty, length, payload_bytes, self.availHeapBudget());
    }
    pub fn allocBytes(self: *Machine, str_ty: TypeId, bytes: []const u8) !u64 {
        if (bytes.len > std.math.maxInt(u32)) return error.MemoryExhausted;
        if (str_ty == ty.TEXT and !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        const h = try self.allocObj(str_ty, @intCast(bytes.len), bytes.len);
        if (bytes.len > 0) @memcpy(Pool.payload(h)[0..bytes.len], bytes);
        return @intFromPtr(h);
    }
    pub fn resetAndPush(self: *Machine, f: *const Fn, closure: u64, args: []const Value) !void {
        self.clearDone();
        self.state = .ready;
        try self.pushFrame(f, closure, args, NONE_SLOT);
    }
    pub fn eval(self: *Machine, src: []const u8, opts: compile_mod.CompileOpts, args: []const Value) !void {
        var tx = self.beginMetaTx();
        defer tx.rollback();
        var co = opts;
        co.grants = self.grants;
        const f = try self.compileAndOwn(src, co);
        try tx.commit();
        try self.resetAndPush(f, 0, args);
    }
    pub fn allocSlots(self: *Machine, obj_ty: TypeId, vals: []const Value) !u64 {
        const types = &self.rt.types;
        const d = types.get(obj_ty);
        if (types.isRecord(obj_ty)) {
            if (vals.len != d.fields.len) return error.ArityMismatch;
            for (vals, d.fields) |v, f| try self.validateValue(v, f.ty);
        } else if (types.isVec(obj_ty)) {
            for (vals) |v| try self.validateValue(v, d.inner);
        } else return error.TypeMismatch;
        const h = try self.allocObj(obj_ty, @intCast(vals.len), vals.len * 8);
        const dst = Pool.slots(@intFromPtr(h));
        for (vals, 0..) |v, i| {
            if (types.isRef(v.ty)) Pool.retain(v.bits);
            dst[i] = v.bits;
        }
        return @intFromPtr(h);
    }
    pub fn allocBox(self: *Machine, obj_ty: TypeId, length_or_tag: u32, val_ty: TypeId, val_bits: u64) !u64 {
        const h = try self.allocObj(obj_ty, length_or_tag, 8);
        if (self.rt.types.isRef(val_ty)) Pool.retain(val_bits);
        Pool.slots(@intFromPtr(h))[0] = val_bits;
        return @intFromPtr(h);
    }
    pub fn allocUnion(self: *Machine, obj_ty: TypeId, tag: u32, val: Value) !u64 {
        const types = &self.rt.types;
        if (obj_ty >= types.count()) return error.InvalidType;
        const d = types.get(obj_ty);
        if (d.kind != .@"union" or tag >= d.fields.len) return error.TypeMismatch;
        try self.validateValue(val, d.fields[tag].ty);
        return self.allocBox(obj_ty, tag, val.ty, val.bits);
    }
    pub fn fail(self: *Machine, reason: []const u8) State {
        self.state = .{ .failed = .{ .reason = reason } };
        return self.state;
    }
    pub fn dispatchYield(self: *Machine) !Value {
        if (self.state != .yield) return error.InvalidState;
        const he = self.rt.hosts.items[self.state.yield.host_id];
        return he.func(he.ctx, self, self.state.yield.args) catch |e| {
            _ = self.fail(@errorName(e));
            return e;
        };
    }
    pub fn formatStackTrace(self: *const Machine, w: *std.Io.Writer) !void {
        var i = self.frames.items.len;
        while (i > 0) {
            i -= 1;
            const f = self.frames.items[i].func;
            try w.print("  at {s}:{d} in {s}\n", .{ if (f.origin.len > 0) f.origin else "<main>", f.src_line, if (f.name.len > 0) f.name else "<entry>" });
        }
    }
    pub fn invoke(self: *Machine, callee: u64, args: []const Value, ret_slot: u32) !u32 {
        if (elu.hostId(callee)) |hid| {
            if (hid >= self.rt.hosts.items.len or !elu.hasGrant(self.grants, hid)) return error.AuthorityDenied;
            if (args.len != self.rt.types.get(self.rt.hosts.items[hid].sig).fields.len) return error.ArityMismatch;
            self.clearYieldArgs();
            self.yield_args.appendSlice(self.allocator(), args) catch return error.MemoryExhausted;
            for (args) |a| if (self.rt.types.isRef(a.ty)) Pool.retain(a.bits);
            self.state = .{ .yield = .{ .host_id = @intCast(hid), .args = self.yield_args.items, .ret_slot = ret_slot } };
            return 2;
        }
        if (!Pool.isLive(callee) or self.rt.types.get(Pool.hdr(callee).ty).kind != .fn_type) return error.InvalidReference;
        try self.pushFrame(@ptrFromInt(Pool.slots(callee)[0]), callee, args, ret_slot);
        return 3;
    }
    pub fn advance(self: *Machine, quantum: u64, reply: ?Value) !State {
        const types = &self.rt.types;
        switch (self.state) {
            .done, .failed => return self.state,
            .yield => |req| {
                const val = reply orelse return self.state;
                try self.validateValue(val, types.get(self.rt.hosts.items[req.host_id].sig).inner);
                self.clearYieldArgs();
                if (req.ret_slot == NONE_SLOT) {
                    self.state = .{ .done = val };
                    return self.state;
                }
                self.writeSlot(req.ret_slot, val.ty, val.bits);
                self.state = .ready;
            },
            .ready => {},
        }
        var slice: RunSlice = .{ .ctx = .{ .credit = 0, .machine = @ptrCast(self) }, .slice_start = 0, .quantum_left = quantum };
        self.cur_slice = &slice;
        defer self.cur_slice = null;
        while (self.frames.items.len > 0 and slice.quantum_left > 0) {
            const fr = self.topFrame();
            slice.ctx = .{ .credit = 0, .resume_ptr = if (fr.resume_off == 0) 0 else @intFromPtr(fr.func.code.ptr) + fr.resume_off, .machine = @ptrCast(self) };
            slice.sync(self.fuel);
            const st = fr.func.call(&slice.ctx, self.slots.items[fr.slots_off..].ptr);
            if (self.settleSlice()) return self.fail("fuel exhausted");
            switch (st) {
                0 => if (self.finishFrame(.{ .ty = types.get(fr.func.sig).inner, .bits = slice.ctx.result })) return self.state,
                1 => {
                    self.topFrame().resume_off = @intCast(slice.ctx.resume_off);
                    if (self.fuel == 0) return self.fail("fuel exhausted");
                },
                2 => {
                    if (slice.ctx.resume_off != 0 and self.frames.items.len > 0) self.topFrame().resume_off = @intCast(slice.ctx.resume_off);
                    return self.state;
                },
                3 => if (slice.ctx.resume_off != 0 and self.frames.items.len >= 2) {
                    self.frames.items[self.frames.items.len - 2].resume_off = @intCast(slice.ctx.resume_off);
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
            if (self.handles.items.len >= elu.MAX_HANDLES) return error.InsufficientAllowance;
            try self.handles.append(self.allocator(), .{});
            break :blk self.handles.items.len - 1;
        };
        self.handles.items[idx].kind = kind;
        return (@as(u64, self.handles.items[idx].gen) << 16) | @as(u64, @intCast(idx + 1));
    }
    fn lookupSlot(self: anytype, hid: u64) if (@TypeOf(self) == *Machine) ?*HandleSlot else ?*const HandleSlot {
        const raw = hid & 0xffff;
        if (raw == 0 or raw > self.handles.items.len) return null;
        const sl = &self.handles.items[@intCast(raw - 1)];
        return if (sl.gen == (hid >> 16)) sl else null;
    }
    pub fn attach(self: *Machine, ch: *Machine, total_fuel: u64, total_bytes: u64) !u64 {
        if (self.settleSlice()) return error.FuelExhausted;
        self.handles.ensureUnusedCapacity(self.allocator(), 1) catch return error.MemoryExhausted;
        if (total_fuel > self.fuel or self.memUsed() +| total_bytes > self.allowance.bytes) return error.InsufficientAllowance;
        const id = try self.allocSlot(.{ .child = ch });
        self.fuel -= total_fuel;
        self.allowance.bytes -= total_bytes;
        if (self.cur_slice) |sl| sl.sync(self.fuel);
        return id;
    }
    pub fn getChild(self: anytype, cid: u64) if (@TypeOf(self) == *Machine) ?*Machine else ?*const Machine {
        const sl = self.lookupSlot(cid) orelse return null;
        return if (sl.kind == .child) sl.kind.child else null;
    }
    pub fn reclaimHandle(self: *Machine, hid: u64) void {
        if (self.lookupSlot(hid)) |sl| self.releaseSlot(sl, true);
    }
    pub fn allocHostHandle(self: *Machine, res: HostResource) !u64 {
        return self.allocSlot(.{ .host = res });
    }
    pub fn trackExtRef(self: *Machine, v: Value) !void {
        if (self.rt.types.isRef(v.ty) and v.bits != 0) self.ext_refs.append(self.allocator(), v.bits) catch return error.MemoryExhausted;
    }
    pub fn getHostHandle(self: *Machine, hid: u64, tag: ?u8) !*anyopaque {
        const sl = self.lookupSlot(hid) orelse return error.InvalidHandle;
        return if (sl.kind == .host and (tag == null or sl.kind.host.tag == tag.?)) sl.kind.host.ptr else error.InvalidHandle;
    }
};
