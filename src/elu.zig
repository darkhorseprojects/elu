const std = @import("std");
pub const ty = @import("type.zig");
pub const mem = @import("mem.zig");
pub const emit = @import("emit.zig");
pub const compile_mod = @import("compile.zig");
pub const graph = @import("graph.zig");

pub const TypeId = ty.TypeId;
pub const Pool = mem.Pool;
pub const Fn = emit.Fn;
pub const CodeUnit = emit.CodeUnit;
pub const HOST_BIT = mem.HOST_BIT;
pub const Grants = u64;
pub const ALL_GRANTS: Grants = std.math.maxInt(u64);
pub const MAX_HANDLES: usize = 4096;
pub const NONE_SLOT: u32 = std.math.maxInt(u32);

pub fn hasGrant(g: Grants, id: usize) bool {
    return id < 64 and (g & (@as(u64, 1) << @intCast(id))) != 0;
}
pub fn hostId(bits: u64) ?usize {
    return if ((bits & HOST_BIT) != 0) @intCast(bits & ~HOST_BIT) else null;
}

pub const Diag = struct {
    line: u32 = 1,
    col: u32 = 1,
    span: u16 = 1,
    orig_buf: [128]u8 = undefined,
    orig_len: usize = 0,
    line_buf: [256]u8 = undefined,
    line_len: usize = 0,
    msg_buf: [256]u8 = undefined,
    msg_len: usize = 0,
    pub fn msg(self: *const Diag) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }
    pub fn origin(self: *const Diag) []const u8 {
        return self.orig_buf[0..self.orig_len];
    }
    pub fn srcLine(self: *const Diag) []const u8 {
        return self.line_buf[0..self.line_len];
    }
    pub fn setLoc(self: *Diag, orig: []const u8, line: u32, col: u32, span: u16, sl: []const u8) void {
        self.line = line;
        self.col = col;
        self.span = span;
        self.orig_len = @min(orig.len, self.orig_buf.len);
        @memcpy(self.orig_buf[0..self.orig_len], orig[0..self.orig_len]);
        self.line_len = @min(sl.len, self.line_buf.len);
        @memcpy(self.line_buf[0..self.line_len], sl[0..self.line_len]);
    }
    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        self.msg_len = if (std.fmt.bufPrint(&self.msg_buf, fmt, args)) |b| b.len else |_| 0;
    }
    pub fn setType(self: *Diag, types: *const ty.Table, exp: TypeId, got: TypeId) void {
        var b1: [128]u8 = undefined;
        var b2: [128]u8 = undefined;
        var w1 = std.Io.Writer.fixed(&b1);
        var w2 = std.Io.Writer.fixed(&b2);
        types.formatType(exp, &w1) catch {};
        types.formatType(got, &w2) catch {};
        self.set("expected {s}, got {s}", .{ w1.buffered(), w2.buffered() });
    }
    pub fn format(self: *const Diag, w: *std.Io.Writer, err_name: []const u8) !void {
        const orig = if (self.orig_len > 0) self.origin() else "<main>";
        if (self.msg_len > 0) try w.print("error ({s}:{d}:{d}): {s} ({s})\n", .{ orig, self.line, self.col, self.msg(), err_name }) else try w.print("error ({s}:{d}:{d}): {s}\n", .{ orig, self.line, self.col, err_name });
        if (self.line_len > 0) {
            try w.print("  {d} | {s}\n    | ", .{ self.line, self.srcLine() });
            for (1..self.col) |_| try w.writeByte(' ');
            for (0..@max(@as(usize, 1), self.span)) |_| try w.writeByte('^');
            try w.writeByte('\n');
        }
    }
};

pub const MetaMark = struct { types: usize, syms: usize };
pub const HostFn = *const fn (*anyopaque, *Machine, []const Value) anyerror!Value;
pub const HostEntry = struct { name: []const u8, sig: TypeId, func: HostFn, ctx: *anyopaque };
pub const Cleanup = struct { ptr: *anyopaque, free_fn: *const fn (*anyopaque) void };
pub const SourceResolver = *const fn (*anyopaque, []const u8, []const u8, Grants, std.mem.Allocator) ?[]const u8;
pub const Allowance = struct { fuel: u64 = 10_000_000, bytes: u64 = 16 * 1024 * 1024 };
pub const Value = struct { ty: TypeId, bits: u64 = 0 };
pub const HostResource = struct { ptr: *anyopaque, close_fn: *const fn (*anyopaque) callconv(.c) void, tag: u8 = 0 };
pub const CompileOpts = compile_mod.CompileOpts;
pub const SpawnOpts = struct { compile: CompileOpts = .{}, allowance: Allowance = .{}, args: []const Value = &.{} };
pub const State = union(enum) { ready, done: Value, yield: struct { host_id: u32, args: []const Value, ret_slot: u32 }, failed: struct { reason: []const u8 } };
pub const Frame = struct { func: *const Fn, closure: u64 = 0, slots_off: u32 = 0, resume_off: u32 = 0, ret_slot: u32 = NONE_SLOT, own_closure: bool = false };

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    types: ty.Table,
    syms: std.ArrayList([]const u8) = .empty,
    sym_map: std.StringHashMapUnmanaged(u32) = .empty,
    hosts: std.ArrayList(HostEntry) = .empty,
    cleanups: std.ArrayList(Cleanup) = .empty,
    src_resolver: ?SourceResolver = null,
    src_ctx: ?*anyopaque = null,
    diag: Diag = .{},
    meta_mu: std.atomic.Mutex = .unlocked,
    code_bytes: std.atomic.Value(usize) = .init(0),
    active_workers: std.atomic.Value(u32) = .init(0),
    max_workers: u32 = 8,

    pub fn init(gpa: std.mem.Allocator) !Runtime {
        return .{ .gpa = gpa, .types = try ty.Table.init(gpa) };
    }
    pub fn deinit(self: *Runtime) void {
        for (self.cleanups.items) |c| c.free_fn(c.ptr);
        self.cleanups.deinit(self.gpa);
        for (self.syms.items) |s| self.gpa.free(s);
        self.syms.deinit(self.gpa);
        self.sym_map.deinit(self.gpa);
        self.hosts.deinit(self.gpa);
        self.types.deinit();
    }
    pub fn lockMeta(self: *Runtime) void {
        while (!self.meta_mu.tryLock()) std.atomic.spinLoopHint();
    }
    pub fn unlockMeta(self: *Runtime) void {
        self.meta_mu.unlock();
    }
    pub fn mark(self: *const Runtime) MetaMark {
        return .{ .types = self.types.count(), .syms = self.syms.items.len };
    }
    pub fn rollback(self: *Runtime, mk: MetaMark) void {
        self.types.lock();
        self.types.rollback(mk.types);
        self.types.unlock();
        while (self.syms.items.len > mk.syms) {
            const s = self.syms.pop().?;
            _ = self.sym_map.remove(s);
            self.gpa.free(s);
        }
    }
    pub fn internSymbol(self: *Runtime, name: []const u8) !u32 {
        self.lockMeta();
        defer self.unlockMeta();
        if (self.sym_map.get(name)) |id| return id;
        if (self.syms.items.len >= 65536) return error.OutOfMemory;
        const dup = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(dup);
        const id: u32 = @intCast(self.syms.items.len);
        try self.syms.append(self.gpa, dup);
        try self.sym_map.put(self.gpa, dup, id);
        return id;
    }
    pub fn sym(self: *const Runtime, id: u32) []const u8 {
        return self.syms.items[id];
    }
    pub fn symCount(self: *const Runtime) usize {
        return self.syms.items.len;
    }
    pub fn registerAuthority(self: *Runtime, name: []const u8, sig: TypeId, func: HostFn, ctx: *anyopaque) !u32 {
        self.lockMeta();
        defer self.unlockMeta();
        for (self.hosts.items, 0..) |h, i| if (std.mem.eql(u8, h.name, name)) return @intCast(i);
        if (self.hosts.items.len >= 64) return error.OutOfMemory;
        const id: u32 = @intCast(self.hosts.items.len);
        try self.hosts.append(self.gpa, .{ .name = name, .sig = sig, .func = func, .ctx = ctx });
        return id;
    }
    pub fn setSourceResolver(self: *Runtime, r: SourceResolver, ctx: *anyopaque) void {
        self.src_resolver = r;
        self.src_ctx = ctx;
    }
    pub fn spawn(self: *Runtime, src: []const u8, opts: SpawnOpts) !*Machine {
        return Machine.open(self, src, opts);
    }
    pub fn restore(self: *Runtime, bytes: []const u8, allowance: Allowance) !*Machine {
        return graph.restoreMachine(self, bytes, allowance);
    }
    pub fn borrowBytes(m: *const Machine, val: Value) ![]const u8 {
        const d = m.rt.types.get(val.ty);
        if (d.kind != .text and !(m.rt.types.isVec(val.ty) and d.inner == ty.U8)) return error.TypeMismatch;
        return if (Pool.isLive(val.bits) and Pool.hdr(val.bits).ty == val.ty) Pool.bytes(val.bits) else error.InvalidReference;
    }
};

const HandleSlot = struct { gen: u48 = 1, kind: union(enum) { empty, child: *Machine, host: HostResource } = .empty };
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
    rt: *Runtime,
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
    fuel_used: u64 = 0,
    meta_used: usize = 0,
    state: State = .ready,
    grants: Grants = ALL_GRANTS,
    cur_slice: ?*RunSlice = null,
    shared_pool: ?*Pool = null,
    par_depth: u8 = 0,

    fn availBytes(p: *anyopaque) u64 {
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
        mark: MetaMark,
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
            self.committed = true;
        }
        pub fn rollback(self: *MetaTx) void {
            if (self.committed) return;
            self.m.rt.lockMeta();
            self.m.rt.rollback(self.mark);
            self.m.rt.unlockMeta();
            self.m.meta_used = self.prev_used;
        }
    };
    pub fn beginMetaTx(self: *Machine) MetaTx {
        return .{ .m = self, .mark = self.rt.mark(), .before_meta = self.rt.types.meta_bytes, .prev_used = self.meta_used };
    }

    pub fn init(rt: *Runtime, allowance: Allowance, grants: Grants) !*Machine {
        if (allowance.bytes < 256) return error.MemoryExhausted;
        const m = try rt.gpa.create(Machine);
        m.* = .{ .rt = rt, .budget = .{ .backing = rt.gpa, .ctx = @ptrCast(m), .avail_fn = availBytes }, .pool = .{ .gpa = rt.gpa }, .allowance = allowance, .fuel = allowance.fuel, .grants = grants };
        return m;
    }
    pub fn compileAndOwn(self: *Machine, src: []const u8, opts: CompileOpts) !*Fn {
        var c_opts = opts;
        c_opts.max_bytes = @intCast(self.allowance.bytes -| self.memUsed());
        const f = compile_mod.compile(self.rt, self.rt.gpa, src, c_opts) catch |e| return if (e == error.OutOfMemory) error.MemoryExhausted else e;
        errdefer f.unit.deinit();
        try self.ownUnit(f.unit);
        return f;
    }
    pub fn open(rt: *Runtime, src: []const u8, opts: SpawnOpts) !*Machine {
        const m = try Machine.init(rt, opts.allowance, opts.compile.grants);
        errdefer m.close();
        var tx = m.beginMetaTx();
        defer tx.rollback();
        const f = try m.compileAndOwn(src, opts.compile);
        try tx.commit();
        try m.pushFrame(f, 0, opts.args, NONE_SLOT);
        return m;
    }
    pub fn ownUnit(self: *Machine, unit: *CodeUnit) !void {
        const sz = unit.byteSize();
        if (self.memUsed() + sz > self.allowance.bytes) return error.MemoryExhausted;
        self.owned_units.append(self.allocator(), unit) catch return error.MemoryExhausted;
        self.budget.used += sz;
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
    fn releaseFrame(self: *Machine, fr: Frame) void {
        const p = self.activePool();
        const types = &self.rt.types;
        for (fr.func.slots, 0..) |st, i| if (types.isRef(st) and self.slots.items[fr.slots_off + i] != 0) p.release(types, self.slots.items[fr.slots_off + i]);
        if (fr.own_closure) p.release(types, fr.closure);
    }
    pub fn close(self: *Machine) void {
        const p = self.activePool();
        const types = &self.rt.types;
        for (self.handles.items) |*sl| self.releaseSlot(sl, false);
        while (self.frames.pop()) |fr| {
            self.releaseFrame(fr);
            self.slots.items.len = fr.slots_off;
        }
        for (self.yield_args.items) |ya| if (types.isRef(ya.ty)) p.release(types, ya.bits);
        for (self.ext_refs.items) |eb| p.release(types, eb);
        if (self.state == .done and types.isRef(self.state.done.ty)) p.release(types, self.state.done.bits);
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
        self.fuel_used += actual;
        sl.quantum_left -|= spent;
        return spent > actual;
    }
    pub fn chargeFuel(self: *Machine, cost: u64) !void {
        if (self.settleSlice()) return error.FuelExhausted;
        if (cost > self.fuel) return error.FuelExhausted;
        self.fuel -= cost;
        self.fuel_used += cost;
        if (self.cur_slice) |sl| {
            sl.quantum_left -|= cost;
            sl.sync(self.fuel);
        }
    }
    pub fn validateValue(self: *const Machine, val: Value, expected: TypeId) !void {
        const types = &self.rt.types;
        if (val.ty != expected) return error.TypeMismatch;
        const d = types.get(expected);
        if (!types.isRef(expected)) return if (ty.normScalar(d, val.bits) == val.bits) {} else error.InvalidCast;
        if (d.kind == .opt and val.bits == 0) return;
        if (d.kind == .fn_type and hostId(val.bits) != null) return if (hostId(val.bits).? < self.rt.hosts.items.len) {} else error.InvalidReference;
        if (!Pool.isLive(val.bits)) return error.InvalidReference;
        if (!types.objMatches(expected, Pool.hdr(val.bits).ty)) return error.TypeMismatch;
    }
    pub fn pushFrame(self: *Machine, f: *const Fn, closure: u64, args: []const Value, ret_slot: u32) !void {
        if (f.unit.rt != self.rt) return error.InvalidReference;
        if (self.frames.items.len >= 4096) return error.StackOverflow;
        const sig = self.rt.types.get(f.sig);
        if (args.len != sig.fields.len) return error.ArityMismatch;
        const off: u32 = @intCast(self.slots.items.len);
        self.slots.appendNTimes(self.allocator(), 0, f.slots.len) catch return error.MemoryExhausted;
        errdefer self.slots.items.len = off;
        for (args, sig.fields, 0..) |a, pf, i| {
            try self.validateValue(a, pf.ty);
            if (self.rt.types.isRef(pf.ty)) Pool.retain(a.bits);
            self.slots.items[off + i] = a.bits;
        }
        const own = closure != 0 and (self.frames.items.len == 0 or self.topFrame().closure != closure);
        if (own) Pool.retain(closure);
        self.frames.append(self.allocator(), .{ .func = f, .closure = closure, .slots_off = off, .ret_slot = ret_slot, .own_closure = own }) catch {
            if (own) self.activePool().release(&self.rt.types, closure);
            for (args, sig.fields) |a, pf| if (self.rt.types.isRef(pf.ty)) self.activePool().release(&self.rt.types, a.bits);
            return error.MemoryExhausted;
        };
    }
    pub fn finishFrame(self: *Machine, ret_val: Value) bool {
        const fr = self.frames.pop().?;
        const types = &self.rt.types;
        const p = self.activePool();
        if (types.isRef(ret_val.ty)) Pool.retain(ret_val.bits);
        self.releaseFrame(fr);
        self.slots.items.len = fr.slots_off;
        if (fr.ret_slot == NONE_SLOT) {
            if (self.state == .done and types.isRef(self.state.done.ty)) p.release(types, self.state.done.bits);
            self.state = .{ .done = ret_val };
            return true;
        }
        if (self.slots.items[fr.ret_slot] != 0 and types.isRef(ret_val.ty)) p.release(types, self.slots.items[fr.ret_slot]);
        self.slots.items[fr.ret_slot] = ret_val.bits;
        return false;
    }
    pub fn allocObj(self: *Machine, obj_ty: TypeId, length: u32, payload_bytes: usize) !*mem.ObjHeader {
        try self.chargeFuel(1 + payload_bytes / 64);
        return self.activePool().alloc(obj_ty, length, payload_bytes, self.availHeapBudget());
    }
    pub fn allocBytes(self: *Machine, str_ty: TypeId, bytes: []const u8) !u64 {
        if (str_ty == ty.TEXT and !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        const h = try self.allocObj(str_ty, @intCast(bytes.len), bytes.len);
        if (bytes.len > 0) @memcpy(Pool.payload(h)[0..bytes.len], bytes);
        return @intFromPtr(h);
    }
    pub fn resetAndPush(self: *Machine, f: *const Fn, closure: u64, args: []const Value) !void {
        if (self.state == .done and self.rt.types.isRef(self.state.done.ty)) self.activePool().release(&self.rt.types, self.state.done.bits);
        self.state = .ready;
        try self.pushFrame(f, closure, args, NONE_SLOT);
    }
    pub fn eval(self: *Machine, src: []const u8, opts: CompileOpts, args: []const Value) !void {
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
        if (hostId(callee)) |hid| {
            if (hid >= self.rt.hosts.items.len or !hasGrant(self.grants, hid)) return error.AuthorityDenied;
            if (args.len != self.rt.types.get(self.rt.hosts.items[hid].sig).fields.len) return error.ArityMismatch;
            const p = self.activePool();
            for (self.yield_args.items) |ya| if (self.rt.types.isRef(ya.ty)) p.release(&self.rt.types, ya.bits);
            self.yield_args.clearRetainingCapacity();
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
        const p = self.activePool();
        switch (self.state) {
            .done, .failed => return self.state,
            .yield => |req| {
                const val = reply orelse return self.state;
                try self.validateValue(val, types.get(self.rt.hosts.items[req.host_id].sig).inner);
                for (self.yield_args.items) |ya| if (types.isRef(ya.ty)) p.release(types, ya.bits);
                self.yield_args.clearRetainingCapacity();
                if (req.ret_slot == NONE_SLOT) {
                    self.state = .{ .done = val };
                    return self.state;
                }
                if (self.slots.items[req.ret_slot] != 0 and types.isRef(val.ty)) p.release(types, self.slots.items[req.ret_slot]);
                self.slots.items[req.ret_slot] = val.bits;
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
    pub fn getChild(self: *Machine, cid: u64) ?*Machine {
        const sl = self.lookupSlot(cid) orelse return null;
        return if (sl.kind == .child) sl.kind.child else null;
    }
    pub fn getChildConst(self: *const Machine, cid: u64) ?*const Machine {
        const raw = cid & 0xffff;
        if (raw == 0 or raw > self.handles.items.len) return null;
        const sl = self.handles.items[@intCast(raw - 1)];
        return if (sl.gen == (cid >> 16) and sl.kind == .child) sl.kind.child else null;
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

// --- Runtime Ops & Emergent N-Way Auto-Parallelism ---

pub const OpTag = enum(u8) { bin, bytes, load_cap, load_self, closure, cast, opt_wrap, node_dyn, node_fix, get, set, copy, clone, vector, retain_mov, field_get, field_set, tail_prep, call, par_group, spawn, step, view, restore, fail };
pub const ParGroupSpec = struct { callees: []const u16, arg_lists: []const []const u16, dsts: []const u16 };

pub fn packInt(d: ty.Desc, v: i128) !u64 {
    if (d.signed) {
        const mn: i128 = -(@as(i128, 1) << @intCast(d.bits - 1));
        return if (v >= mn and v <= -mn - 1) @bitCast(@as(i64, @intCast(v))) else error.InvalidCast;
    }
    return if (v >= 0 and v <= (@as(i128, 1) << @intCast(d.bits)) - 1) @intCast(v) else error.InvalidCast;
}
pub fn packOp(tag: OpTag, dst: u16, a: u16, x: u16) u64 {
    return (@as(u64, @backingInt(tag)) << 48) | (@as(u64, dst) << 32) | (@as(u64, a) << 16) | x;
}
pub fn rtOp(ctx: *emit.ExecCtx, a_pack: u64, b: u64, c: u64) callconv(.c) u32 {
    const m: *Machine = @ptrCast(@alignCast(ctx.machine));
    return execOp(m, @fromBackingInt(@as(u8, @truncate(a_pack >> 48))), @truncate(a_pack >> 32), @truncate(a_pack >> 16), @truncate(a_pack), b, c) catch |e| {
        _ = m.fail(@errorName(e));
        return 2;
    };
}
pub fn readPacked(types: *const ty.Table, t: TypeId, pay: [*]const u8, idx: usize) u64 {
    return ty.normScalar(types.get(t), readElem(pay, types.bitWidth(t), idx));
}
fn readElem(pay: [*]const u8, bits: u32, idx: usize) u64 {
    return switch (bits) {
        0 => 0,
        1 => (pay[idx >> 3] >> @intCast(idx & 7)) & 1,
        8 => pay[idx],
        16 => std.mem.readInt(u16, pay[idx * 2 ..][0..2], .little),
        32 => std.mem.readInt(u32, pay[idx * 4 ..][0..4], .little),
        else => std.mem.readInt(u64, pay[idx * 8 ..][0..8], .little),
    };
}
fn writeElem(pay: [*]u8, bits: u32, idx: usize, val: u64) void {
    switch (bits) {
        0 => {},
        1 => if ((val & 1) != 0) {
            pay[idx >> 3] |= @as(u8, 1) << @intCast(idx & 7);
        } else {
            pay[idx >> 3] &= ~(@as(u8, 1) << @intCast(idx & 7));
        },
        8 => pay[idx] = @truncate(val),
        16 => std.mem.writeInt(u16, pay[idx * 2 ..][0..2], @truncate(val), .little),
        32 => std.mem.writeInt(u32, pay[idx * 4 ..][0..4], @truncate(val), .little),
        else => std.mem.writeInt(u64, pay[idx * 8 ..][0..8], val, .little),
    }
}
fn cloneVal(m: *Machine, t: TypeId, bits: u64) anyerror!u64 {
    const types = &m.rt.types;
    if (!types.isRef(t) or bits == 0 or hostId(bits) != null) return bits;
    const h = Pool.hdr(bits);
    const pl = types.payloadLen(h.ty, h.length);
    const nh = try m.allocObj(h.ty, h.length, pl);
    if (pl > 0) @memcpy(Pool.payload(nh)[0..pl], Pool.payload(h)[0..pl]);
    try types.forEachSlot(.ref, h.ty, h.length, Pool.payload(nh), m, struct {
        fn f(cm: *Machine, slot: *u64, st: TypeId) !void {
            slot.* = try cloneVal(cm, st, slot.*);
        }
    }.f);
    return @intFromPtr(nh);
}
fn setSlot(m: *Machine, idx: usize, t: TypeId, bits: u64) void {
    if (m.slots.items[idx] != 0 and m.rt.types.isRef(t)) m.activePool().release(&m.rt.types, m.slots.items[idx]);
    m.slots.items[idx] = bits;
}
fn evalBin(types: *const ty.Table, op: emit.Op, t: TypeId, a: u64, b: u64) !u64 {
    const d = types.get(t);
    if (op == .eq and (d.kind == .text or (d.kind == .node and d.fields.len == 0 and d.inner == ty.U8))) return @intFromBool(std.mem.eql(u8, Pool.bytes(a), Pool.bytes(b)));
    if (d.kind == .float) {
        const fa: f64 = if (d.bits == 32) @as(f32, @bitCast(@as(u32, @truncate(a)))) else @bitCast(a);
        const fb: f64 = if (d.bits == 32) @as(f32, @bitCast(@as(u32, @truncate(b)))) else @bitCast(b);
        return switch (op) {
            .eq => @intFromBool(fa == fb),
            .lt => @intFromBool(fa < fb),
            .le => @intFromBool(fa <= fb),
            else => blk: {
                const r: f64 = switch (op) {
                    .add => fa + fb,
                    .sub => fa - fb,
                    .mul => fa * fb,
                    .div => fa / fb,
                    .rem => @rem(fa, fb),
                    else => return error.TypeMismatch,
                };
                break :blk if (d.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(r)))) else @bitCast(r);
            },
        };
    }
    if (op == .eq) return @intFromBool(a == b);
    if (d.kind != .int) return error.TypeMismatch;
    if (op == .lt or op == .le) {
        const lt = if (d.signed) ty.sext(a, d.bits) < ty.sext(b, d.bits) else (a & ty.maskBits(d.bits)) < (b & ty.maskBits(d.bits));
        return @intFromBool(if (op == .lt) lt else (lt or a == b));
    }
    const raw: u64 = switch (op) {
        .add => a +% b,
        .sub => a -% b,
        .mul => a *% b,
        .band => a & b,
        .bor => a | b,
        .bxor => a ^ b,
        .div, .rem => blk: {
            if (b == 0) return error.DivByZero;
            if (d.signed) {
                const sa = ty.sext(a, d.bits);
                const sb = ty.sext(b, d.bits);
                const mn: i64 = if (d.bits == 64) std.math.minInt(i64) else -(@as(i64, 1) << @intCast(d.bits - 1));
                if (sa == mn and sb == -1) break :blk if (op == .div) @bitCast(mn) else 0;
                break :blk @bitCast(if (op == .div) @divTrunc(sa, sb) else @rem(sa, sb));
            }
            const ua = a & ty.maskBits(d.bits);
            const ub = b & ty.maskBits(d.bits);
            break :blk if (op == .div) ua / ub else ua % ub;
        },
        .shl => if (b >= d.bits) 0 else a << @intCast(b),
        .shr => if (b >= d.bits) (if (d.signed and ty.sext(a, d.bits) < 0) ~@as(u64, 0) else 0) else if (d.signed) @bitCast(ty.sext(a, d.bits) >> @intCast(b)) else (a & ty.maskBits(d.bits)) >> @intCast(b),
        else => unreachable,
    };
    return ty.normScalar(d, raw);
}
fn evalCast(m: *Machine, st: TypeId, dt: TypeId, raw: u64) !u64 {
    const types = &m.rt.types;
    if (st == dt) {
        if (types.isRef(st)) Pool.retain(raw);
        return raw;
    }
    if (dt == ty.ANY) {
        const h = try m.allocObj(ty.ANY, st, 8);
        if (types.isRef(st)) Pool.retain(raw);
        Pool.slots(@intFromPtr(h))[0] = raw;
        return @intFromPtr(h);
    }
    if (st == ty.ANY) {
        const h = Pool.hdr(raw);
        if (h.length != dt) return error.TypeMismatch;
        const inner = Pool.slots(raw)[0];
        if (types.isRef(dt)) Pool.retain(inner);
        return inner;
    }
    const sd = types.get(st);
    const dd = types.get(dt);
    if (sd.kind == .text and types.isVec(dt) and dd.inner == ty.U8) return m.allocBytes(dt, Pool.bytes(raw));
    if (types.isVec(st) and sd.inner == ty.U8 and dd.kind == .text) return m.allocBytes(ty.TEXT, Pool.bytes(raw));
    if (sd.kind == .int and dd.kind == .int) return ty.normScalar(dd, raw);
    if (sd.kind == .bool and dd.kind == .int) return raw & 1;
    if (sd.kind == .int and dd.kind == .bool) return @intFromBool(raw != 0);
    if (sd.kind == .int and dd.kind == .float) {
        const f: f64 = if (sd.signed) @floatFromInt(ty.sext(raw, sd.bits)) else @floatFromInt(raw & ty.maskBits(sd.bits));
        return if (dd.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(f)))) else @bitCast(f);
    }
    if (sd.kind == .float and dd.kind == .int) {
        const f: f64 = if (sd.bits == 32) @as(f32, @bitCast(@as(u32, @truncate(raw)))) else @bitCast(raw);
        if (!std.math.isFinite(f)) return error.InvalidCast;
        if (dd.signed) {
            const mn: f64 = if (dd.bits == 64) -9223372036854775808.0 else -@as(f64, @floatFromInt(@as(u64, 1) << @intCast(dd.bits - 1)));
            const mx: f64 = if (dd.bits == 64) 9223372036854775808.0 else @floatFromInt(@as(u64, 1) << @intCast(dd.bits - 1));
            if (f < mn or f >= mx) return error.InvalidCast;
            return ty.normScalar(dd, @bitCast(@as(i64, @intFromFloat(f))));
        }
        const mx: f64 = if (dd.bits == 64) 18446744073709551616.0 else @floatFromInt(@as(u64, 1) << @intCast(dd.bits));
        if (f < 0 or f >= mx) return error.InvalidCast;
        return ty.normScalar(dd, @as(u64, @intFromFloat(f)));
    }
    if (sd.kind == .float and dd.kind == .float) return if (sd.bits == 32 and dd.bits == 64) @bitCast(@as(f64, @as(f32, @bitCast(@as(u32, @truncate(raw)))))) else @as(u32, @bitCast(@as(f32, @floatCast(@as(f64, @bitCast(raw))))));
    return error.InvalidCast;
}

const ParTaskRes = struct { val: Value = .{ .ty = ty.UNIT, .bits = 0 }, fail_reason: ?[]const u8 = null, fuel_left: u64 = 0, fuel_used: u64 = 0 };
fn runParTask(parent: *Machine, callee: u64, args: []const Value, fuel: u64, out: *ParTaskRes) void {
    var wm: Machine = .{ .rt = parent.rt, .budget = .{ .backing = parent.rt.gpa, .ctx = undefined, .avail_fn = Machine.availBytes }, .pool = .{ .gpa = parent.rt.gpa }, .allowance = parent.allowance, .fuel = fuel, .grants = 0, .shared_pool = parent.activePool(), .par_depth = parent.par_depth + 1 };
    wm.budget.ctx = @ptrCast(&wm);
    defer {
        out.fuel_left = wm.fuel;
        out.fuel_used = wm.fuel_used;
        while (wm.frames.pop()) |fr| {
            wm.releaseFrame(fr);
            wm.slots.items.len = fr.slots_off;
        }
        wm.frames.deinit(wm.allocator());
        wm.slots.deinit(wm.allocator());
        wm.yield_args.deinit(wm.allocator());
    }
    const ch = Pool.hdr(callee);
    const lc: u64 = if (ch.length == 0) blk: {
        const lh = wm.activePool().alloc(ch.ty, 0, 8, wm.availHeapBudget()) catch break :blk callee;
        Pool.slots(@intFromPtr(lh))[0] = Pool.slots(callee)[0];
        break :blk @intFromPtr(lh);
    } else callee;
    defer if (lc != callee) wm.activePool().release(&parent.rt.types, lc);
    wm.pushFrame(@ptrFromInt(Pool.slots(lc)[0]), lc, args, NONE_SLOT) catch |e| {
        out.fail_reason = @errorName(e);
        return;
    };
    const st = wm.advance(fuel, null) catch |e| {
        out.fail_reason = @errorName(e);
        return;
    };
    switch (st) {
        .done => |dv| out.val = dv,
        .failed => |fi| out.fail_reason = fi.reason,
        else => out.fail_reason = "fuel exhausted",
    }
}
fn disjointGroup(fns: []const *const Fn, arg_vals: []const []const Value) bool {
    for (0..fns.len) |i| if (fns[i].mut_mask != 0) for (arg_vals[i], 0..) |ai, pi| if (pi < 32 and (fns[i].mut_mask & (@as(u32, 1) << @intCast(pi))) != 0) for (0..fns.len) |j| if (j != i) for (arg_vals[j]) |aj| if (aj.bits == ai.bits and ai.bits != 0) return false;
    return true;
}
fn execParGroup(m: *Machine, dst: u16, spec: *const ParGroupSpec) !u32 {
    const k = spec.callees.len;
    const fr = m.topFrame();
    const s = m.slots.items[fr.slots_off..];
    if (k > 8 or m.par_depth >= 3 or m.rt.max_workers == 0) {
        s[dst] = 1;
        return 0;
    }
    if (m.settleSlice()) return error.FuelExhausted;
    if (m.quantumLeft() < m.fuel or m.fuel < 2048) {
        s[dst] = 1;
        return 0;
    }
    var callees: [8]u64 = undefined;
    var fns: [8]*const Fn = undefined;
    var arg_buf: [8][emit.MAX_ARITY]Value = undefined;
    var arg_slices: [8][]const Value = undefined;
    for (0..k) |i| {
        const c = s[spec.callees[i]];
        if (hostId(c) != null or !Pool.isLive(c)) {
            s[dst] = 1;
            return 0;
        }
        callees[i] = c;
        fns[i] = @ptrFromInt(Pool.slots(c)[0]);
        if (fns[i].has_effect) {
            s[dst] = 1;
            return 0;
        }
        for (spec.arg_lists[i], 0..) |idx, j| arg_buf[i][j] = .{ .ty = fr.func.slots[idx], .bits = s[idx] };
        arg_slices[i] = arg_buf[i][0..spec.arg_lists[i].len];
    }
    if (!disjointGroup(fns[0..k], arg_slices[0..k]) or m.rt.active_workers.load(.acquire) >= m.rt.max_workers) {
        s[dst] = 1;
        return 0;
    }
    const slice = m.fuel / k;
    m.fuel -= slice * k;
    var res: [8]ParTaskRes = @splat(.{});
    var threads: [8]?std.Thread = @splat(null);
    for (1..k) |i| if (m.rt.active_workers.load(.acquire) < m.rt.max_workers) {
        _ = m.rt.active_workers.fetchAdd(1, .acq_rel);
        threads[i] = std.Thread.spawn(.{}, runParTask, .{ m, callees[i], arg_slices[i], slice, &res[i] }) catch blk: {
            _ = m.rt.active_workers.fetchSub(1, .release);
            break :blk null;
        };
    };
    runParTask(m, callees[0], arg_slices[0], slice, &res[0]);
    for (1..k) |i| {
        if (threads[i]) |t| {
            t.join();
            _ = m.rt.active_workers.fetchSub(1, .release);
        } else runParTask(m, callees[i], arg_slices[i], slice, &res[i]);
    }
    for (0..k) |i| {
        m.fuel += res[i].fuel_left;
        m.fuel_used += res[i].fuel_used;
    }
    for (0..k) |i| if (res[i].fail_reason) |r| {
        for (0..k) |j| if (res[j].fail_reason == null and m.rt.types.isRef(res[j].val.ty)) m.activePool().release(&m.rt.types, res[j].val.bits);
        _ = m.fail(r);
        return 2;
    };
    const base = m.topFrame().slots_off;
    for (0..k) |i| setSlot(m, base + spec.dsts[i], res[i].val.ty, res[i].val.bits);
    m.slots.items[base + dst] = 0;
    return 0;
}

fn simdFlt(comptime T: type, op: emit.Op, dp: [*]u8, ap: [*]const u8, bp: [*]const u8, n: usize) void {
    const W = comptime std.simd.suggestVectorLength(T) orelse 4;
    const d: [*]T = @ptrCast(@alignCast(dp));
    const a: [*]const T = @ptrCast(@alignCast(ap));
    const b: [*]const T = @ptrCast(@alignCast(bp));
    var i: usize = 0;
    while (i + W <= n) : (i += W) {
        const va: @Vector(W, T) = a[i..][0..W].*;
        const vb: @Vector(W, T) = b[i..][0..W].*;
        d[i..][0..W].* = switch (op) {
            .add => va + vb,
            .sub => va - vb,
            .mul => va * vb,
            .div => va / vb,
            else => unreachable,
        };
    }
    while (i < n) : (i += 1) d[i] = switch (op) {
        .add => a[i] + b[i],
        .sub => a[i] - b[i],
        .mul => a[i] * b[i],
        .div => a[i] / b[i],
        else => unreachable,
    };
}
fn simdVec(types: *const ty.Table, op: emit.Op, et: TypeId, dp: [*]u8, ap: [*]const u8, bp: [*]const u8, n: usize) !void {
    if (et == ty.F64) return simdFlt(f64, op, dp, ap, bp, n);
    if (et == ty.F32) return simdFlt(f32, op, dp, ap, bp, n);
    const bw = types.bitWidth(et);
    for (0..n) |i| writeElem(dp, bw, i, try evalBin(types, op, et, readPacked(types, et, ap, i), readPacked(types, et, bp, i)));
}
fn execOp(m: *Machine, tag: OpTag, dst: u16, a: u16, x: u16, b: u64, c: u64) !u32 {
    const types = &m.rt.types;
    const fr = m.topFrame();
    const base = fr.slots_off;
    const s = m.slots.items[base..];
    switch (tag) {
        .retain_mov => {
            Pool.retain(s[a]);
            setSlot(m, base + dst, fr.func.slots[dst], s[a]);
            return 0;
        },
        .field_get => {
            const v = Pool.slots(s[a])[x];
            Pool.retain(v);
            setSlot(m, base + dst, fr.func.slots[dst], v);
            return 0;
        },
        .field_set => {
            const ps = &Pool.slots(s[dst])[a];
            Pool.retain(s[x]);
            if (ps.* != 0) m.activePool().release(types, ps.*);
            ps.* = s[x];
            return 0;
        },
        .tail_prep => {
            const av: [*]const u16 = @ptrFromInt(b);
            var tmp: [emit.MAX_ARITY]u64 = undefined;
            for (0..a) |i| {
                tmp[i] = s[av[i]];
                if (types.isRef(fr.func.slots[i])) Pool.retain(tmp[i]);
            }
            for (fr.func.slots, 0..) |st, i| if (types.isRef(st)) {
                if (s[i] != 0) m.activePool().release(types, s[i]);
                s[i] = 0;
            };
            for (0..a) |i| s[i] = tmp[i];
            return 0;
        },
        .par_group => return execParGroup(m, dst, @ptrFromInt(b)),
        .call => {
            const callee = s[a];
            var vals: [emit.MAX_ARITY]Value = undefined;
            if (x > 0) for (0..x) |i| {
                const idx = @as([*]const u16, @ptrFromInt(b))[i];
                vals[i] = .{ .ty = fr.func.slots[idx], .bits = s[idx] };
            };
            if (c != 0) {
                const popped = m.frames.pop().?;
                const is_cl = hostId(callee) == null;
                if (is_cl) Pool.retain(callee);
                for (vals[0..x]) |v| if (types.isRef(v.ty)) Pool.retain(v.bits);
                m.releaseFrame(popped);
                m.slots.items.len = popped.slots_off;
                const r = m.invoke(callee, vals[0..x], popped.ret_slot);
                if (is_cl) m.activePool().release(types, callee);
                for (vals[0..x]) |v| if (types.isRef(v.ty)) m.activePool().release(types, v.bits);
                return r;
            }
            return m.invoke(callee, vals[0..x], base + dst);
        },
        .fail => {
            _ = m.fail(if (a < fr.func.slots.len and fr.func.slots[a] == ty.SYMBOL and s[a] < m.rt.symCount()) m.rt.sym(@intCast(s[a])) else "explicit fail");
            return 2;
        },
        else => {},
    }
    const val: u64 = switch (tag) {
        .bin => try evalBin(types, @fromBackingInt(@as(u8, @truncate(b))), fr.func.slots[a], s[a], s[x]),
        .bytes => try m.allocBytes(@intCast(x), @as([*]const u8, @ptrFromInt(b))[0..@intCast(c)]),
        .load_cap => blk: {
            const v = Pool.slots(fr.closure)[1 + a];
            if (types.isRef(fr.func.slots[dst])) Pool.retain(v);
            break :blk v;
        },
        .load_self => blk: {
            Pool.retain(fr.closure);
            break :blk fr.closure;
        },
        .closure => blk: {
            const h = try m.allocObj(fr.func.slots[dst], x, (@as(usize, x) + 1) * 8);
            const ps = Pool.slots(@intFromPtr(h));
            ps[0] = b;
            if (x > 0) for (0..x) |i| {
                const ci = @as([*]const u16, @ptrFromInt(c))[i];
                ps[1 + i] = s[ci];
                if (types.isRef(fr.func.slots[ci])) Pool.retain(s[ci]);
            };
            break :blk @intFromPtr(h);
        },
        .cast => if (x != 0) ty.normScalar(types.get(@intCast(b)), s[a]) else try evalCast(m, fr.func.slots[a], @intCast(b), s[a]),
        .clone => try cloneVal(m, fr.func.slots[a], s[a]),
        .opt_wrap => blk: {
            const h = try m.allocObj(@intCast(b), 1, 8);
            if (types.isRef(fr.func.slots[a])) Pool.retain(s[a]);
            Pool.slots(@intFromPtr(h))[0] = s[a];
            break :blk @intFromPtr(h);
        },
        .node_dyn => blk: {
            const count: u32 = @intCast(s[a]);
            const dt: TypeId = @intCast(b);
            const et = types.get(dt).inner;
            const bw = types.bitWidth(et);
            const h = try m.allocObj(dt, count, (@as(usize, count) * bw + 7) / 8);
            if (s[x] != 0) {
                try m.chargeFuel(1 + count / 16);
                const is_ref = types.isRef(et);
                for (0..count) |i| {
                    if (is_ref) Pool.retain(s[x]);
                    writeElem(Pool.payload(h), bw, i, s[x]);
                }
            }
            break :blk @intFromPtr(h);
        },
        .node_fix => blk: {
            const dt: TypeId = @intCast(b);
            const fs = types.get(dt).fields;
            const h = try m.allocObj(dt, @intCast(fs.len), fs.len * 8);
            const ps = Pool.slots(@intFromPtr(h));
            if (fs.len > 0) for (0..fs.len) |i| {
                const vi = @as([*]const u16, @ptrFromInt(c))[i];
                ps[i] = s[vi];
                if (types.isRef(fs[i].ty)) Pool.retain(s[vi]);
            };
            break :blk @intFromPtr(h);
        },
        .get => blk: {
            const h = Pool.hdr(s[a]);
            if (s[x] >= h.length) return error.OutOfBounds;
            if (h.ty == ty.TEXT) break :blk Pool.payload(h)[@intCast(s[x])];
            const et = types.get(h.ty).inner;
            const v = ty.normScalar(types.get(et), readElem(Pool.payload(h), types.bitWidth(et), @intCast(s[x])));
            if (types.isRef(et)) Pool.retain(v);
            break :blk v;
        },
        .set => blk: {
            const obj = s[a];
            const idx = s[@intCast(b)];
            const h = Pool.hdr(obj);
            if (idx >= h.length) return error.OutOfBounds;
            const et = types.get(h.ty).inner;
            const nv = s[x];
            if (et == ty.ANY and Pool.containsPtr(types, nv, obj)) return error.InvalidReference;
            const bw = types.bitWidth(et);
            if (types.isRef(et)) {
                Pool.retain(nv);
                const old = readElem(Pool.payload(h), bw, @intCast(idx));
                if (old != 0) m.activePool().release(types, old);
            }
            writeElem(Pool.payload(h), bw, @intCast(idx), nv);
            Pool.retain(obj);
            break :blk obj;
        },
        .copy => blk: {
            const av: [*]const u16 = @ptrFromInt(b);
            const dst_o = s[av[0]];
            const doff = s[av[1]];
            const src_o = s[av[2]];
            const soff = s[av[3]];
            const n = s[av[4]];
            const dh = Pool.hdr(dst_o);
            const sh = Pool.hdr(src_o);
            if (doff > dh.length or n > dh.length - doff or soff > sh.length or n > sh.length - soff) return error.OutOfBounds;
            try m.chargeFuel(1 + n / 32);
            const et = types.get(dh.ty).inner;
            const bw = types.bitWidth(et);
            const dp = Pool.payload(dh);
            const sp = Pool.payload(sh);
            const is_ref = types.isRef(et);
            if (bw >= 8 and !is_ref) {
                const step = bw / 8;
                const d_sl = dp[@intCast(doff * step)..@intCast((doff + n) * step)];
                const s_sl = sp[@intCast(soff * step)..@intCast((soff + n) * step)];
                if (dst_o == src_o and doff > soff) std.mem.copyBackwards(u8, d_sl, s_sl) else std.mem.copyForwards(u8, d_sl, s_sl);
            } else for (0..@intCast(n)) |k| {
                const i = if (dst_o == src_o and doff > soff) @as(usize, @intCast(n)) - 1 - k else k;
                const v = readElem(sp, bw, @intCast(soff + i));
                if (et == ty.ANY and Pool.containsPtr(types, v, dst_o)) return error.InvalidReference;
                if (is_ref) {
                    Pool.retain(v);
                    const old = readElem(dp, bw, @intCast(doff + i));
                    if (old != 0) m.activePool().release(types, old);
                }
                writeElem(dp, bw, @intCast(doff + i), v);
            }
            Pool.retain(dst_o);
            break :blk dst_o;
        },
        .vector => blk: {
            const ha = Pool.hdr(s[a]);
            const hb = Pool.hdr(s[x]);
            const dst_o = s[@intCast(b)];
            const hd = Pool.hdr(dst_o);
            if (ha.length != hb.length or ha.length != hd.length) return error.OutOfBounds;
            try m.chargeFuel(1 + ha.length / 8);
            const et = types.get(ha.ty).inner;
            const op: emit.Op = @fromBackingInt(@as(u8, @truncate(c)));
            try simdVec(types, op, et, Pool.payload(hd), Pool.payload(ha), Pool.payload(hb), ha.length);
            Pool.retain(dst_o);
            break :blk dst_o;
        },
        .spawn => blk: {
            const alloc = m.allocator();
            const av: [*]const u16 = @ptrFromInt(b);
            const src_copy = alloc.dupe(u8, Pool.bytes(s[av[0]])) catch return error.MemoryExhausted;
            defer alloc.free(src_copy);
            try m.chargeFuel(10 + src_copy.len / 8);
            var env_graph: []u8 = &.{};
            defer if (env_graph.len > 0) alloc.free(env_graph);
            const et = fr.func.slots[av[1]];
            if (et != ty.UNIT) {
                for (types.get(et).fields) |f| if (f.name.len == 0 or f.ty == ty.HANDLE) return error.TypeMismatch;
                env_graph = try graph.view(alloc, m, .{ .ty = et, .bits = s[av[1]] }, .{ .payer = m });
            }
            var tx = m.beginMetaTx();
            defer tx.rollback();
            const sub_fuel = s[av[2]];
            const sub_bytes = s[av[3]];
            if (sub_fuel > m.fuel or m.memUsed() +| sub_bytes > m.allowance.bytes) return error.InsufficientAllowance;
            const ch = try Machine.open(m.rt, src_copy, .{ .compile = .{ .env = if (env_graph.len > 0) .{ .graph = env_graph } else .none, .grants = 0 }, .allowance = .{ .fuel = sub_fuel, .bytes = sub_bytes } });
            errdefer ch.close();
            try tx.charge();
            const cid = try m.attach(ch, sub_fuel, sub_bytes);
            try tx.commit();
            break :blk cid;
        },
        .step => blk: {
            const alloc = m.allocator();
            const ch = m.getChild(s[a]) orelse return error.InvalidHandle;
            if (m.settleSlice()) return error.FuelExhausted;
            const st = try ch.advance(@min(s[x], m.quantumLeft()), null);
            var sv: Value = .{ .ty = ty.ANY, .bits = 0 };
            const sname: []const u8 = switch (st) {
                .ready => "ready",
                .yield => "yield",
                .failed => |fi| fblk: {
                    const tb = try m.allocBytes(ty.TEXT, fi.reason);
                    defer m.activePool().release(types, tb);
                    sv = .{ .ty = ty.ANY, .bits = try evalCast(m, ty.TEXT, ty.ANY, tb) };
                    m.reclaimHandle(s[a]);
                    break :fblk "failed";
                },
                .done => |dv| dblk: {
                    if (dv.ty == ty.HANDLE) return error.UnserializableValue;
                    const gbytes = try graph.view(alloc, ch, dv, .{ .payer = m });
                    defer alloc.free(gbytes);
                    const iv = try graph.restore(m, gbytes);
                    sv = .{ .ty = ty.ANY, .bits = try evalCast(m, iv.ty, ty.ANY, iv.bits) };
                    if (types.isRef(iv.ty)) m.activePool().release(types, iv.bits);
                    m.reclaimHandle(s[a]);
                    break :dblk "done";
                },
            };
            if (sv.bits == 0) sv = .{ .ty = ty.ANY, .bits = try evalCast(m, ty.UNIT, ty.ANY, 0) };
            const nh = try m.allocObj(@intCast(b), 2, 16);
            Pool.slots(@intFromPtr(nh))[0] = try m.rt.internSymbol(sname);
            Pool.slots(@intFromPtr(nh))[1] = sv.bits;
            break :blk @intFromPtr(nh);
        },
        .view => blk: {
            const gbytes = try graph.view(m.allocator(), m, .{ .ty = fr.func.slots[a], .bits = s[a] }, .{ .payer = m });
            defer m.allocator().free(gbytes);
            break :blk try m.allocBytes(fr.func.slots[dst], gbytes);
        },
        .restore => blk: {
            const v = try graph.restoreKind(m, Pool.bytes(s[a]), if (b == ty.HANDLE) 1 else if (b == ty.ANY) null else 0);
            if (b == ty.ANY) {
                const av = try evalCast(m, v.ty, ty.ANY, v.bits);
                if (types.isRef(v.ty)) m.activePool().release(types, v.bits);
                break :blk av;
            }
            if (v.ty != b) {
                if (types.isRef(v.ty)) m.activePool().release(types, v.bits);
                return error.TypeMismatch;
            }
            break :blk v.bits;
        },
        else => unreachable,
    };
    setSlot(m, base + dst, fr.func.slots[dst], val);
    return 0;
}
