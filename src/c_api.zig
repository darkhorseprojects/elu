const std = @import("std");
const elu = @import("elu");
const ty = elu.ty;

const c_alloc = std.heap.smp_allocator;

pub const CValue = extern struct { ty: u32, bits: u64 };
pub const CState = extern struct {
    kind: u32,
    value: CValue,
    yield_host_id: u32,
    yield_args: ?[*]const CValue,
    yield_argc: usize,
    fail_reason: ?[*:0]const u8,
};
pub const CError = extern struct {
    line: u32,
    col: u32,
    span: u16,
    origin: [*]const u8,
    origin_len: usize,
    msg: [*]const u8,
    msg_len: usize,
};
pub const CHostCb = *const fn (?*anyopaque, *elu.Machine, ?[*]const CValue, usize, *CValue) callconv(.c) c_int;

const CRuntime = struct {
    rt: elu.Runtime,
    tramps: std.ArrayList(*HostTramp) = .empty,
};

const HostTramp = struct {
    cb: CHostCb,
    user_ctx: ?*anyopaque,
    name: []u8,
    fn call(p: *anyopaque, m: *elu.Machine, args: []const elu.Value) anyerror!elu.Value {
        const self: *HostTramp = @ptrCast(@alignCast(p));
        var cargs: [elu.emit.MAX_ARITY]CValue = undefined;
        for (args, 0..) |a, i| cargs[i] = .{ .ty = a.ty, .bits = a.bits };
        var out: CValue = .{ .ty = ty.UNIT, .bits = 0 };
        const rc = self.cb(self.user_ctx, m, if (args.len > 0) &cargs else null, args.len, &out);
        if (rc != 0) return error.HostCallbackFailed;
        return .{ .ty = out.ty, .bits = out.bits };
    }
};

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
    for (r.tramps.items) |t| {
        c_alloc.free(t.name);
        c_alloc.destroy(t);
    }
    r.tramps.deinit(c_alloc);
    r.rt.deinit();
    c_alloc.destroy(r);
}

export fn elu_last_error(cr: ?*const CRuntime, out: ?*CError) void {
    const r = cr orelse return;
    const o = out orelse return;
    const orig = r.rt.errOrigin();
    const msg = r.rt.errMsg();
    o.* = .{ .line = r.rt.err_line, .col = r.rt.err_col, .span = r.rt.err_span, .origin = orig.ptr, .origin_len = orig.len, .msg = msg.ptr, .msg_len = msg.len };
}

export fn elu_compile(cr: ?*CRuntime, src: ?[*]const u8, src_len: usize, grants: u64) ?*elu.Fn {
    const r = cr orelse return null;
    const s = if (src) |p| p[0..src_len] else return null;
    return elu.compile_mod.compileWithGrants(&r.rt, c_alloc, s, null, &.{}, grants, .none, null, elu.MAX_CODE_BYTES) catch null;
}

export fn elu_fn_release(f: ?*elu.Fn) void {
    if (f) |fp| fp.unit.release();
}

export fn elu_register_host(cr: ?*CRuntime, name_z: ?[*:0]const u8, param_tys: ?[*]const u32, param_count: usize, ret_ty: u32, cb: CHostCb, user_ctx: ?*anyopaque, is_async: bool) i32 {
    const r = cr orelse return -1;
    const nz = name_z orelse return -1;
    if (param_count > elu.emit.MAX_ARITY) return -1;
    var fs: [elu.emit.MAX_ARITY]ty.Field = undefined;
    if (param_count > 0) {
        const pts = param_tys orelse return -1;
        for (0..param_count) |i| fs[i] = .{ .ty = pts[i] };
    }
    const sig = r.rt.types.intern(.fn_type, fs[0..param_count], ret_ty) catch return -1;
    const name_dup = c_alloc.dupe(u8, std.mem.span(nz)) catch return -1;
    errdefer c_alloc.free(name_dup);
    const tramp = c_alloc.create(HostTramp) catch return -1;
    errdefer c_alloc.destroy(tramp);
    tramp.* = .{ .cb = cb, .user_ctx = user_ctx, .name = name_dup };
    r.tramps.append(c_alloc, tramp) catch return -1;
    const id = r.rt.registerAuthority(name_dup, sig, HostTramp.call, @ptrCast(tramp), is_async) catch {
        _ = r.tramps.pop();
        return -1;
    };
    return @intCast(id);
}

export fn elu_machine_new(cr: ?*CRuntime, entry: ?*elu.Fn, fuel: u64, bytes: u64, grants: u64) ?*elu.Machine {
    const r = cr orelse return null;
    const f = entry orelse return null;
    const m = elu.Machine.create(&r.rt, f, &.{}, .{ .fuel = fuel, .bytes = bytes }) catch return null;
    m.grants = grants;
    return m;
}

export fn elu_machine_close(m: ?*elu.Machine) void {
    if (m) |mp| mp.close();
}

export fn elu_advance(m: ?*elu.Machine, quantum: u64, reply: ?*const CValue, out: ?*CState) c_int {
    const mp = m orelse return -1;
    const o = out orelse return -1;
    const rep: ?elu.Value = if (reply) |rv| .{ .ty = rv.ty, .bits = rv.bits } else null;
    const st = mp.advance(quantum, rep) catch return -1;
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
    const mp = m orelse return -1;
    const o = out orelse return -1;
    const slice = if (len == 0) "" else (data orelse return -1)[0..len];
    const bits = mp.allocBytes(ty.TEXT, slice) catch return -1;
    o.* = .{ .ty = ty.TEXT, .bits = bits };
    return 0;
}

export fn elu_borrow_text(m: ?*const elu.Machine, val: CValue, out_ptr: ?*[*]const u8, out_len: ?*usize) c_int {
    const mp = m orelse return -1;
    const bs = elu.Runtime.borrowBytes(mp, .{ .ty = val.ty, .bits = val.bits }) catch return -1;
    if (out_ptr) |p| p.* = bs.ptr;
    if (out_len) |l| l.* = bs.len;
    return 0;
}

export fn elu_view(m: ?*const elu.Machine, val: CValue, out_len: ?*usize) ?[*]u8 {
    const mp = m orelse return null;
    const bytes = elu.graph.view(c_alloc, mp, .{ .ty = val.ty, .bits = val.bits }) catch return null;
    if (out_len) |l| l.* = bytes.len;
    return bytes.ptr;
}

export fn elu_restore(m: ?*elu.Machine, bytes: ?[*]const u8, len: usize, out: ?*CValue) c_int {
    const mp = m orelse return -1;
    const o = out orelse return -1;
    const bp = bytes orelse return -1;
    const v = elu.graph.restore(c_alloc, mp, bp[0..len]) catch return -1;
    o.* = .{ .ty = v.ty, .bits = v.bits };
    return 0;
}

export fn elu_view_machine(m: ?*const elu.Machine, out_len: ?*usize) ?[*]u8 {
    const mp = m orelse return null;
    const bytes = elu.graph.viewMachine(c_alloc, mp) catch return null;
    if (out_len) |l| l.* = bytes.len;
    return bytes.ptr;
}

export fn elu_restore_machine(parent: ?*elu.Machine, bytes: ?[*]const u8, len: usize) u64 {
    const mp = parent orelse return 0;
    const bp = bytes orelse return 0;
    return elu.graph.restoreMachine(c_alloc, mp, bp[0..len]) catch 0;
}

export fn elu_bytes_free(ptr: ?[*]u8, len: usize) void {
    if (ptr) |p| c_alloc.free(p[0..len]);
}
