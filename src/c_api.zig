const std = @import("std");
const elu = @import("elu");
const ty = elu.ty;

const c_alloc = std.heap.c_allocator;

pub const CValue = elu.Value;
pub const CState = extern struct {
    kind: u32 = 0,
    value: CValue = .{ .ty = ty.UNIT, .bits = 0 },
    yield_host_id: u32 = 0,
    yield_args: ?[*]const CValue = null,
    yield_argc: usize = 0,
    fail_reason: ?[*:0]const u8 = null,
};
pub const CError = extern struct { line: u32, col: u32, span: u16, origin: [*]const u8, origin_len: usize, msg: [*]const u8, msg_len: usize };
pub const CHostCb = *const fn (?*anyopaque, *elu.Machine, ?[*]const CValue, usize, *CValue) callconv(.c) c_int;

pub const ExtHost = extern struct {
    rt: *elu.Runtime,
    register_host: *const fn (?*elu.Runtime, ?[*:0]const u8, ?[*]const u32, usize, u32, CHostCb, ?*anyopaque) callconv(.c) i32,
    alloc_text: *const fn (?*elu.Machine, ?[*]const u8, usize, ?*CValue) callconv(.c) c_int,
    alloc_bytes: *const fn (*elu.Machine, ?[*]const u8, usize, *CValue) callconv(.c) c_int,
    borrow_bytes: *const fn (?*const elu.Machine, CValue, ?*[*]const u8, ?*usize) callconv(.c) c_int,
    register_handle: *const fn (*elu.Machine, *anyopaque, *const fn (*anyopaque) callconv(.c) void, u8, *u64) callconv(.c) c_int,
    get_handle: *const fn (*elu.Machine, u64, u8) callconv(.c) ?*anyopaque,
    close_handle: *const fn (*elu.Machine, u64) callconv(.c) c_int,
    intern_vec: *const fn (*elu.Runtime, u32) callconv(.c) u32,
    intern_opt: *const fn (*elu.Runtime, u32) callconv(.c) u32,
    intern_node: *const fn (*elu.Runtime, ?[*]const [*:0]const u8, ?[*]const u32, usize) callconv(.c) u32,
    alloc_slots: *const fn (*elu.Machine, u32, ?[*]const CValue, usize, *CValue) callconv(.c) c_int,
    borrow_slots: *const fn (?*const elu.Machine, CValue, ?*[*]const u64, ?*usize) callconv(.c) c_int,
    intern_sym: *const fn (?*elu.Runtime, ?[*]const u8, usize) callconv(.c) u64,
    intern_union: *const fn (*elu.Runtime, ?[*]const [*:0]const u8, ?[*]const u32, usize) callconv(.c) u32,
    alloc_union: *const fn (*elu.Machine, u32, u32, CValue, *CValue) callconv(.c) c_int,
    borrow_union: *const fn (?*const elu.Machine, CValue, ?*u32, ?*CValue) callconv(.c) c_int,
};

pub const HostTramp = struct {
    cb: CHostCb,
    user_ctx: ?*anyopaque,
    name: []u8,
    fn freeRaw(p: *anyopaque) void {
        const self: *HostTramp = @ptrCast(@alignCast(p));
        c_alloc.free(self.name);
        c_alloc.destroy(self);
    }
    pub fn call(p: *anyopaque, m: *elu.Machine, args: []const elu.Value) anyerror!elu.Value {
        const self: *HostTramp = @ptrCast(@alignCast(p));
        const ext_mark = m.ext_refs.items.len;
        defer {
            const pool = m.activePool();
            while (m.ext_refs.items.len > ext_mark) {
                pool.release(&m.rt.types, m.ext_refs.pop().?);
            }
        }
        var out: CValue = .{ .ty = ty.UNIT, .bits = 0 };
        if (self.cb(self.user_ctx, m, if (args.len > 0) args.ptr else null, args.len, &out) != 0) return error.HostCallbackFailed;
        try m.validateValue(out, m.rt.types.get(m.rt.hosts.items[m.state.yield.host_id].sig).inner);
        if (m.rt.types.isRef(out.ty) and out.bits != 0) elu.Pool.retain(out.bits);
        return out;
    }
};

fn retRef(m: *elu.Machine, v: CValue, out: *CValue) c_int {
    m.trackExtRef(v) catch {
        if (m.rt.types.isRef(v.ty)) m.activePool().release(&m.rt.types, v.bits);
        return -1;
    };
    out.* = v;
    return 0;
}

fn regHostImpl(rt: *elu.Runtime, name_z: [*:0]const u8, param_tys: ?[*]const u32, param_count: usize, ret_ty: u32, cb: CHostCb, user_ctx: ?*anyopaque) !u32 {
    if (param_count > elu.emit.MAX_ARITY or ret_ty >= rt.types.count()) return error.InvalidType;
    var fs: [elu.emit.MAX_ARITY]ty.Field = undefined;
    if (param_count > 0) {
        const pts = param_tys orelse return error.InvalidType;
        for (0..param_count) |i| fs[i] = .{ .ty = if (pts[i] < rt.types.count()) pts[i] else return error.InvalidType };
    }
    const sig = try rt.types.intern(.fn_type, fs[0..param_count], ret_ty);
    const name_dup = try c_alloc.dupe(u8, std.mem.span(name_z));
    errdefer c_alloc.free(name_dup);
    const tramp = try c_alloc.create(HostTramp);
    tramp.* = .{ .cb = cb, .user_ctx = user_ctx, .name = name_dup };
    errdefer c_alloc.destroy(tramp);
    {
        rt.lockMeta();
        defer rt.unlockMeta();
        try rt.cleanups.ensureUnusedCapacity(rt.gpa, 1);
    }
    const hid = try rt.registerAuthority(name_dup, sig, HostTramp.call, @ptrCast(tramp));
    rt.lockMeta();
    defer rt.unlockMeta();
    rt.cleanups.appendAssumeCapacity(.{ .ptr = @ptrCast(tramp), .free_fn = HostTramp.freeRaw });
    return hid;
}

fn allocBufC(m: *elu.Machine, dt: ty.TypeId, dp: ?[*]const u8, n: usize, out: *CValue) c_int {
    return retRef(m, .{ .ty = dt, .bits = m.allocBytes(dt, if (n == 0) "" else (dp orelse return -1)[0..n]) catch return -1 }, out);
}
fn extAllocBytes(m: *elu.Machine, dp: ?[*]const u8, n: usize, out: *CValue) callconv(.c) c_int {
    return allocBufC(m, m.rt.types.internNode(ty.U8) catch return -1, dp, n, out);
}
fn extRegHandle(m: *elu.Machine, ptr: *anyopaque, close_fn: *const fn (*anyopaque) callconv(.c) void, tag: u8, out: *u64) callconv(.c) c_int {
    out.* = m.allocHostHandle(.{ .ptr = ptr, .close_fn = close_fn, .tag = tag }) catch return -1;
    return 0;
}
fn extGetHandle(m: *elu.Machine, hid: u64, tag: u8) callconv(.c) ?*anyopaque {
    return m.getHostHandle(hid, tag) catch null;
}
fn extCloseHandle(m: *elu.Machine, hid: u64) callconv(.c) c_int {
    _ = m.getHostHandle(hid, null) catch return -1;
    m.reclaimHandle(hid);
    return 0;
}
fn extInternVec(rt: *elu.Runtime, elem: u32) callconv(.c) u32 {
    return if (elem < rt.types.count()) rt.types.internNode(elem) catch 0 else 0;
}
fn extInternOpt(rt: *elu.Runtime, inner: u32) callconv(.c) u32 {
    return if (inner < rt.types.count()) rt.types.internOpt(inner) catch 0 else 0;
}
fn internFields(rt: *elu.Runtime, kind: ty.Kind, names: ?[*]const [*:0]const u8, tys: ?[*]const u32, count: usize, req_names: bool) u32 {
    if (req_names and (count == 0 or names == null)) return 0;
    const ts = tys orelse if (count == 0) undefined else return 0;
    const fs = c_alloc.alloc(ty.Field, count) catch return 0;
    defer c_alloc.free(fs);
    for (0..count) |i| {
        if (ts[i] >= rt.types.count()) return 0;
        const nm = if (names) |ns| std.mem.span(ns[i]) else "";
        if (req_names and nm.len == 0) return 0;
        fs[i] = .{ .name = nm, .ty = ts[i] };
    }
    return rt.types.intern(kind, fs, ty.UNIT) catch 0;
}
fn liveHdr(m: ?*const elu.Machine, val: CValue) ?struct { *const elu.Machine, *elu.mem.ObjHeader } {
    const mp = m orelse return null;
    if (val.ty >= mp.rt.types.count() or !elu.Pool.isLive(val.bits)) return null;
    const h = elu.Pool.hdr(val.bits);
    return if (h.ty == val.ty) .{ mp, h } else null;
}
fn extInternNode(rt: *elu.Runtime, names: ?[*]const [*:0]const u8, tys: ?[*]const u32, count: usize) callconv(.c) u32 {
    return internFields(rt, .node, names, tys, count, false);
}
fn extAllocSlots(m: *elu.Machine, nty: u32, vals: ?[*]const CValue, count: usize, out: *CValue) callconv(.c) c_int {
    if (count > 0 and vals == null) return -1;
    return retRef(m, .{ .ty = nty, .bits = m.allocSlots(nty, if (count > 0) vals.?[0..count] else &.{}) catch return -1 }, out);
}
fn extBorrowSlots(m: ?*const elu.Machine, val: CValue, out_slots: ?*[*]const u64, out_len: ?*usize) callconv(.c) c_int {
    const mp, const h = liveHdr(m, val) orelse return -1;
    if (!mp.rt.types.isRecord(val.ty) and !mp.rt.types.isVec(val.ty)) return -1;
    if (out_slots) |p| p.* = elu.Pool.slots(val.bits);
    if (out_len) |l| l.* = h.length;
    return 0;
}
fn extInternSym(rt: ?*elu.Runtime, ptr: ?[*]const u8, len: usize) callconv(.c) u64 {
    const r = rt orelse return 0;
    return r.internSymbol(if (len == 0) "" else (ptr orelse return 0)[0..len]) catch 0;
}
fn extInternUnion(rt: *elu.Runtime, names: ?[*]const [*:0]const u8, tys: ?[*]const u32, count: usize) callconv(.c) u32 {
    return internFields(rt, .@"union", names, tys, count, true);
}
fn extAllocUnion(m: *elu.Machine, uty: u32, tag: u32, val: CValue, out: *CValue) callconv(.c) c_int {
    return retRef(m, .{ .ty = uty, .bits = m.allocUnion(uty, tag, val) catch return -1 }, out);
}
fn extBorrowUnion(m: ?*const elu.Machine, val: CValue, out_tag: ?*u32, out_val: ?*CValue) callconv(.c) c_int {
    const mp, const h = liveHdr(m, val) orelse return -1;
    const d = mp.rt.types.get(val.ty);
    if (d.kind != .@"union" or h.length >= d.fields.len) return -1;
    if (out_tag) |t| t.* = h.length;
    if (out_val) |v| v.* = .{ .ty = d.fields[h.length].ty, .bits = elu.Pool.slots(val.bits)[0] };
    return 0;
}

const LoadedLib = struct {
    lib: std.DynLib,
    fn freeRaw(p: *anyopaque) void {
        const self: *LoadedLib = @ptrCast(@alignCast(p));
        self.lib.close();
        c_alloc.destroy(self);
    }
};

pub fn loadExtension(rt: *elu.Runtime, path: []const u8) !void {
    const holder = try c_alloc.create(LoadedLib);
    errdefer c_alloc.destroy(holder);
    holder.* = .{ .lib = try std.DynLib.open(path) };
    errdefer holder.lib.close();
    const init_fn = holder.lib.lookup(*const fn (*const ExtHost) callconv(.c) bool, "elu_ext_init") orelse return error.MissingExtInit;
    const h: ExtHost = .{
        .rt = rt,
        .register_host = elu_register_host,
        .alloc_text = elu_alloc_text,
        .alloc_bytes = extAllocBytes,
        .borrow_bytes = elu_borrow_text,
        .register_handle = extRegHandle,
        .get_handle = extGetHandle,
        .close_handle = extCloseHandle,
        .intern_vec = extInternVec,
        .intern_opt = extInternOpt,
        .intern_node = extInternNode,
        .alloc_slots = extAllocSlots,
        .borrow_slots = extBorrowSlots,
        .intern_sym = extInternSym,
        .intern_union = extInternUnion,
        .alloc_union = extAllocUnion,
        .borrow_union = extBorrowUnion,
    };
    if (!init_fn(&h)) return error.ExtInitFailed;
    rt.lockMeta();
    defer rt.unlockMeta();
    try rt.cleanups.append(rt.gpa, .{ .ptr = @ptrCast(holder), .free_fn = LoadedLib.freeRaw });
}

export fn elu_runtime_new() ?*elu.Runtime {
    const rt = c_alloc.create(elu.Runtime) catch return null;
    rt.* = elu.Runtime.init(c_alloc) catch {
        c_alloc.destroy(rt);
        return null;
    };
    return rt;
}
export fn elu_runtime_free(rt: ?*elu.Runtime) void {
    const r = rt orelse return;
    r.deinit();
    c_alloc.destroy(r);
}
export fn elu_last_error(rt: ?*const elu.Runtime, out: ?*CError) void {
    const d = &(rt orelse return).diag;
    (out orelse return).* = .{ .line = d.line, .col = d.col, .span = d.span, .origin = d.origin().ptr, .origin_len = d.origin().len, .msg = d.msg().ptr, .msg_len = d.msg().len };
}
export fn elu_register_host(rt: ?*elu.Runtime, name_z: ?[*:0]const u8, param_tys: ?[*]const u32, param_count: usize, ret_ty: u32, cb: CHostCb, user_ctx: ?*anyopaque) i32 {
    return @intCast(regHostImpl(rt orelse return -1, name_z orelse return -1, param_tys, param_count, ret_ty, cb, user_ctx) catch return -1);
}
export fn elu_machine_open(rt: ?*elu.Runtime, src: ?[*]const u8, src_len: usize, fuel: u64, bytes: u64, grants: u64) ?*elu.Machine {
    return (rt orelse return null).spawn((src orelse return null)[0..src_len], .{ .compile = .{ .grants = grants }, .allowance = .{ .fuel = fuel, .bytes = bytes } }) catch null;
}
export fn elu_machine_close(m: ?*elu.Machine) void {
    if (m) |mp| mp.close();
}
export fn elu_advance(m: ?*elu.Machine, quantum: u64, reply: ?*const CValue, out: ?*CState) c_int {
    const mp = m orelse return -1;
    const o = out orelse return -1;
    if (reply) |rv| {
        mp.validateValue(rv.*, rv.ty) catch return -1;
        if (mp.rt.types.isRef(rv.ty) and rv.bits != 0) elu.Pool.retain(rv.bits);
    }
    const st = mp.advance(quantum, if (reply) |rv| rv.* else null) catch {
        if (reply) |rv| if (mp.rt.types.isRef(rv.ty) and rv.bits != 0) mp.activePool().release(&mp.rt.types, rv.bits);
        return -1;
    };
    o.* = switch (st) {
        .ready => .{},
        .yield => |y| .{ .kind = 1, .yield_host_id = y.host_id, .yield_args = if (y.args.len > 0) y.args.ptr else null, .yield_argc = y.args.len },
        .done => |v| .{ .kind = 2, .value = v },
        .failed => |fi| .{ .kind = 3, .fail_reason = @ptrCast(fi.reason.ptr) },
    };
    return 0;
}
export fn elu_dispatch_yield(m: ?*elu.Machine, out_reply: ?*CValue) c_int {
    const mp = m orelse return -1;
    return retRef(mp, mp.dispatchYield() catch return -1, out_reply orelse return -1);
}
export fn elu_stack_trace(m: ?*const elu.Machine, buf: ?[*]u8, buf_len: usize) usize {
    const mp = m orelse return 0;
    const bp = buf orelse return 0;
    if (buf_len == 0) return 0;
    var w: std.Io.Writer = .fixed(bp[0 .. buf_len - 1]);
    mp.formatStackTrace(&w) catch {};
    const n = w.buffered().len;
    bp[n] = 0;
    return n;
}
export fn elu_alloc_text(m: ?*elu.Machine, data: ?[*]const u8, len: usize, out: ?*CValue) c_int {
    return allocBufC(m orelse return -1, ty.BYTES, data, len, out orelse return -1);
}
export fn elu_borrow_text(m: ?*const elu.Machine, val: CValue, out_ptr: ?*[*]const u8, out_len: ?*usize) c_int {
    const bs = elu.Runtime.borrowBytes(m orelse return -1, val) catch return -1;
    if (out_ptr) |p| p.* = bs.ptr;
    if (out_len) |l| l.* = bs.len;
    return 0;
}
fn retBytes(res: anyerror![]u8, out_len: ?*usize) ?[*]u8 {
    const bytes = res catch return null;
    if (out_len) |l| l.* = bytes.len;
    return bytes.ptr;
}
export fn elu_view(m: ?*const elu.Machine, val: CValue, out_len: ?*usize) ?[*]u8 {
    const mp = m orelse return null;
    mp.validateValue(val, val.ty) catch return null;
    return retBytes(elu.graph.view(c_alloc, mp, val, .{}), out_len);
}
export fn elu_restore(m: ?*elu.Machine, bytes: ?[*]const u8, len: usize, out: ?*CValue) c_int {
    const mp = m orelse return -1;
    return retRef(mp, elu.graph.restore(mp, (bytes orelse return -1)[0..len]) catch return -1, out orelse return -1);
}
export fn elu_view_machine(m: ?*const elu.Machine, out_len: ?*usize) ?[*]u8 {
    return retBytes(elu.graph.viewMachine(c_alloc, m orelse return null, .{}), out_len);
}
export fn elu_restore_machine(parent: ?*elu.Machine, bytes: ?[*]const u8, len: usize) u64 {
    return (elu.graph.restoreKind(parent orelse return 0, (bytes orelse return 0)[0..len], 1) catch return 0).bits;
}
export fn elu_bytes_free(ptr: ?[*]u8, len: usize) void {
    if (ptr) |p| c_alloc.free(p[0..len]);
}
