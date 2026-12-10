const std = @import("std");
const elu = @import("elu");
const ty = elu.ty;

const c_alloc = std.heap.c_allocator;

pub const CValue = extern struct { ty: u32, bits: u64 };
pub const CState = extern struct { kind: u32, value: CValue, yield_host_id: u32, yield_args: ?[*]const CValue, yield_argc: usize, fail_reason: ?[*:0]const u8 };
pub const CError = extern struct { line: u32, col: u32, span: u16, origin: [*]const u8, origin_len: usize, msg: [*]const u8, msg_len: usize };
pub const CHostCb = *const fn (?*anyopaque, *elu.Machine, ?[*]const CValue, usize, *CValue) callconv(.c) c_int;

pub const ExtHost = extern struct {
    rt: *anyopaque,
    register_host: *const fn (*anyopaque, [*:0]const u8, ?[*]const u32, usize, u32, CHostCb, ?*anyopaque) callconv(.c) i32,
    alloc_text: *const fn (*elu.Machine, ?[*]const u8, usize, *CValue) callconv(.c) c_int,
    alloc_bytes: *const fn (*elu.Machine, ?[*]const u8, usize, *CValue) callconv(.c) c_int,
    borrow_bytes: *const fn (*const elu.Machine, CValue, *[*]const u8, *usize) callconv(.c) c_int,
    vec_u8_ty: *const fn (*anyopaque) callconv(.c) u32,
    register_handle: *const fn (*elu.Machine, *anyopaque, *const fn (*anyopaque) callconv(.c) void, u8, *u64) callconv(.c) c_int,
    get_handle: *const fn (*elu.Machine, u64, u8) callconv(.c) ?*anyopaque,
    close_handle: *const fn (*elu.Machine, u64) callconv(.c) c_int,
    intern_vec: *const fn (*anyopaque, u32) callconv(.c) u32,
    intern_opt: *const fn (*anyopaque, u32) callconv(.c) u32,
    intern_node: *const fn (*anyopaque, ?[*]const [*:0]const u8, ?[*]const u32, usize) callconv(.c) u32,
    alloc_node: *const fn (*elu.Machine, u32, ?[*]const CValue, usize, *CValue) callconv(.c) c_int,
    alloc_vec_ref: *const fn (*elu.Machine, u32, ?[*]const CValue, usize, *CValue) callconv(.c) c_int,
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
        var cargs: [elu.emit.MAX_ARITY]CValue = undefined;
        for (args, 0..) |a, i| cargs[i] = .{ .ty = a.ty, .bits = a.bits };
        var out: CValue = .{ .ty = ty.UNIT, .bits = 0 };
        if (self.cb(self.user_ctx, m, if (args.len > 0) &cargs else null, args.len, &out) != 0) return error.HostCallbackFailed;
        if (m.rt.types.isRef(out.ty) and out.bits != 0) elu.Pool.retain(out.bits);
        return .{ .ty = out.ty, .bits = out.bits };
    }
};

pub fn registerHostRaw(rt: *elu.Runtime, name_z: [*:0]const u8, param_tys: ?[*]const u32, param_count: usize, ret_ty: u32, cb: CHostCb, user_ctx: ?*anyopaque) i32 {
    if (param_count > elu.emit.MAX_ARITY) return -1;
    var fs: [elu.emit.MAX_ARITY]ty.Field = undefined;
    if (param_count > 0) {
        const pts = param_tys orelse return -1;
        for (0..param_count) |i| fs[i] = .{ .ty = pts[i] };
    }
    const sig = rt.types.intern(.fn_type, fs[0..param_count], ret_ty) catch return -1;
    const name_dup = c_alloc.dupe(u8, std.mem.span(name_z)) catch return -1;
    errdefer c_alloc.free(name_dup);
    const tramp = c_alloc.create(HostTramp) catch return -1;
    errdefer c_alloc.destroy(tramp);
    tramp.* = .{ .cb = cb, .user_ctx = user_ctx, .name = name_dup };
    const id = rt.registerAuthority(name_dup, sig, HostTramp.call, @ptrCast(tramp)) catch return -1;
    rt.lockMeta();
    rt.cleanups.append(rt.gpa, .{ .ptr = @ptrCast(tramp), .free_fn = HostTramp.freeRaw }) catch {};
    rt.unlockMeta();
    return @intCast(id);
}

fn extRegHost(rtp: *anyopaque, nz: [*:0]const u8, pts: ?[*]const u32, pc: usize, rty: u32, cb: CHostCb, uctx: ?*anyopaque) callconv(.c) i32 {
    return registerHostRaw(@ptrCast(@alignCast(rtp)), nz, pts, pc, rty, cb, uctx);
}
fn allocBufC(m: *elu.Machine, dt: ty.TypeId, dp: ?[*]const u8, n: usize, out: *CValue) c_int {
    const v: elu.Value = .{ .ty = dt, .bits = m.allocBytes(dt, if (n == 0) "" else (dp orelse return -1)[0..n]) catch return -1 };
    m.trackExtRef(v) catch {
        m.activePool().release(&m.rt.types, v.bits);
        return -1;
    };
    out.* = .{ .ty = v.ty, .bits = v.bits };
    return 0;
}
fn extAllocText(m: *elu.Machine, dp: ?[*]const u8, n: usize, out: *CValue) callconv(.c) c_int {
    return allocBufC(m, ty.TEXT, dp, n, out);
}
fn extAllocBytes(m: *elu.Machine, dp: ?[*]const u8, n: usize, out: *CValue) callconv(.c) c_int {
    return allocBufC(m, m.rt.types.internNode(ty.U8) catch return -1, dp, n, out);
}
fn extBorrowBytes(m: *const elu.Machine, v: CValue, op: *[*]const u8, ol: *usize) callconv(.c) c_int {
    const bs = elu.Runtime.borrowBytes(m, .{ .ty = v.ty, .bits = v.bits }) catch return -1;
    op.* = bs.ptr;
    ol.* = bs.len;
    return 0;
}
fn extVecU8Ty(rtp: *anyopaque) callconv(.c) u32 {
    return extInternVec(rtp, ty.U8);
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
fn extInternVec(rtp: *anyopaque, elem: u32) callconv(.c) u32 {
    return @as(*elu.Runtime, @ptrCast(@alignCast(rtp))).types.internNode(elem) catch 0;
}
fn extInternOpt(rtp: *anyopaque, inner: u32) callconv(.c) u32 {
    return @as(*elu.Runtime, @ptrCast(@alignCast(rtp))).types.internOpt(inner) catch 0;
}
fn extInternNode(rtp: *anyopaque, names: ?[*]const [*:0]const u8, tys: ?[*]const u32, count: usize) callconv(.c) u32 {
    const fs = c_alloc.alloc(ty.Field, count) catch return 0;
    defer c_alloc.free(fs);
    for (0..count) |i| fs[i] = .{ .name = if (names) |ns| std.mem.span(ns[i]) else "", .ty = (tys orelse return 0)[i] };
    return @as(*elu.Runtime, @ptrCast(@alignCast(rtp))).types.intern(.node, fs, ty.UNIT) catch 0;
}
fn extAllocSlots(m: *elu.Machine, nty: u32, vals: ?[*]const CValue, count: usize, out: *CValue) callconv(.c) c_int {
    if (count > 0 and vals == null) return -1;
    const vs: []elu.Value = if (count > 0) (c_alloc.alloc(elu.Value, count) catch return -1) else &.{};
    defer if (count > 0) c_alloc.free(vs);
    if (vals) |cv| for (0..count) |i| {
        vs[i] = .{ .ty = cv[i].ty, .bits = cv[i].bits };
    };
    const v: elu.Value = .{ .ty = nty, .bits = m.allocSlots(nty, vs) catch return -1 };
    m.trackExtRef(v) catch {
        m.activePool().release(&m.rt.types, v.bits);
        return -1;
    };
    out.* = .{ .ty = v.ty, .bits = v.bits };
    return 0;
}
pub fn extHost(rt: *elu.Runtime) ExtHost {
    return .{
        .rt = @ptrCast(rt),
        .register_host = extRegHost,
        .alloc_text = extAllocText,
        .alloc_bytes = extAllocBytes,
        .borrow_bytes = extBorrowBytes,
        .vec_u8_ty = extVecU8Ty,
        .register_handle = extRegHandle,
        .get_handle = extGetHandle,
        .close_handle = extCloseHandle,
        .intern_vec = extInternVec,
        .intern_opt = extInternOpt,
        .intern_node = extInternNode,
        .alloc_node = extAllocSlots,
        .alloc_vec_ref = extAllocSlots,
    };
}
pub fn loadExtension(rt: *elu.Runtime, path: []const u8) !void {
    var lib = try std.DynLib.open(path);
    const init_fn = lib.lookup(*const fn (*const ExtHost) callconv(.c) bool, "elu_ext_init") orelse return error.MissingExtInit;
    const h = extHost(rt);
    if (!init_fn(&h)) return error.ExtInitFailed;
}

const CRuntime = struct { rt: elu.Runtime };

export fn elu_runtime_new() ?*CRuntime {
    const cr = c_alloc.create(CRuntime) catch return null;
    cr.* = .{ .rt = elu.Runtime.init(c_alloc) catch {
        c_alloc.destroy(cr);
        return null;
    } };
    return cr;
}
export fn elu_runtime_free(cr: ?*CRuntime) void {
    const r = cr orelse return;
    r.rt.deinit();
    c_alloc.destroy(r);
}
export fn elu_last_error(cr: ?*const CRuntime, out: ?*CError) void {
    const d = &(cr orelse return).rt.diag;
    const orig = d.origin();
    const msg = d.msg();
    (out orelse return).* = .{ .line = d.line, .col = d.col, .span = d.span, .origin = orig.ptr, .origin_len = orig.len, .msg = msg.ptr, .msg_len = msg.len };
}
export fn elu_register_host(cr: ?*CRuntime, name_z: ?[*:0]const u8, param_tys: ?[*]const u32, param_count: usize, ret_ty: u32, cb: CHostCb, user_ctx: ?*anyopaque) i32 {
    return registerHostRaw(&(cr orelse return -1).rt, name_z orelse return -1, param_tys, param_count, ret_ty, cb, user_ctx);
}
export fn elu_machine_open(cr: ?*CRuntime, src: ?[*]const u8, src_len: usize, fuel: u64, bytes: u64, grants: u64) ?*elu.Machine {
    const r = cr orelse return null;
    const s = if (src) |p| p[0..src_len] else return null;
    return r.rt.spawn(s, .{ .compile = .{ .grants = if (grants == std.math.maxInt(u64)) elu.ALL_GRANTS else @as(elu.Grants, grants) }, .allowance = .{ .fuel = fuel, .bytes = bytes } }) catch null;
}
export fn elu_machine_close(m: ?*elu.Machine) void {
    if (m) |mp| mp.close();
}
export fn elu_advance(m: ?*elu.Machine, quantum: u64, reply: ?*const CValue, out: ?*CState) c_int {
    const o = out orelse return -1;
    const st = (m orelse return -1).advance(quantum, if (reply) |rv| .{ .ty = rv.ty, .bits = rv.bits } else null) catch return -1;
    o.* = .{ .kind = 0, .value = .{ .ty = ty.UNIT, .bits = 0 }, .yield_host_id = 0, .yield_args = null, .yield_argc = 0, .fail_reason = null };
    switch (st) {
        .ready => o.kind = 0,
        .yield => |y| {
            o.kind = 1;
            o.yield_host_id = y.host_id;
            o.yield_args = if (y.args.len > 0) @ptrCast(y.args.ptr) else null;
            o.yield_argc = y.args.len;
        },
        .done => |v| {
            o.kind = 2;
            o.value = .{ .ty = v.ty, .bits = v.bits };
        },
        .failed => |fi| {
            o.kind = 3;
            o.fail_reason = @ptrCast(fi.reason.ptr);
        },
    }
    return 0;
}
export fn elu_dispatch_yield(m: ?*elu.Machine, out_reply: ?*CValue) c_int {
    const v = (m orelse return -1).dispatchYield() catch return -1;
    (out_reply orelse return -1).* = .{ .ty = v.ty, .bits = v.bits };
    return 0;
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
    return allocBufC(m orelse return -1, ty.TEXT, data, len, out orelse return -1);
}
export fn elu_borrow_text(m: ?*const elu.Machine, val: CValue, out_ptr: ?*[*]const u8, out_len: ?*usize) c_int {
    const bs = elu.Runtime.borrowBytes(m orelse return -1, .{ .ty = val.ty, .bits = val.bits }) catch return -1;
    if (out_ptr) |p| p.* = bs.ptr;
    if (out_len) |l| l.* = bs.len;
    return 0;
}
export fn elu_view(m: ?*const elu.Machine, val: CValue, out_len: ?*usize) ?[*]u8 {
    const bytes = elu.graph.view(c_alloc, m orelse return null, .{ .ty = val.ty, .bits = val.bits }, .{}) catch return null;
    if (out_len) |l| l.* = bytes.len;
    return bytes.ptr;
}
export fn elu_restore(m: ?*elu.Machine, bytes: ?[*]const u8, len: usize, out: ?*CValue) c_int {
    const mp = m orelse return -1;
    const v = elu.graph.restore(mp, (bytes orelse return -1)[0..len]) catch return -1;
    mp.trackExtRef(v) catch {
        if (mp.rt.types.isRef(v.ty)) mp.activePool().release(&mp.rt.types, v.bits);
        return -1;
    };
    (out orelse return -1).* = .{ .ty = v.ty, .bits = v.bits };
    return 0;
}
export fn elu_view_machine(m: ?*const elu.Machine, out_len: ?*usize) ?[*]u8 {
    const bytes = elu.graph.viewMachine(c_alloc, m orelse return null, .{}) catch return null;
    if (out_len) |l| l.* = bytes.len;
    return bytes.ptr;
}
export fn elu_restore_machine(parent: ?*elu.Machine, bytes: ?[*]const u8, len: usize) u64 {
    return (elu.graph.restoreKind(parent orelse return 0, (bytes orelse return 0)[0..len], 1) catch return 0).bits;
}
export fn elu_bytes_free(ptr: ?[*]u8, len: usize) void {
    if (ptr) |p| c_alloc.free(p[0..len]);
}
