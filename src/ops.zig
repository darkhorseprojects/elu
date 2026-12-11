const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const mem = @import("mem.zig");
const emit = @import("emit.zig");
const graph = @import("graph.zig");

const TypeId = ty.TypeId;
const Pool = mem.Pool;
const Fn = emit.Fn;
const Machine = elu.Machine;
const Value = elu.Value;

pub const OpTag = enum(u8) { bin, bytes, join, load_cap, load_self, closure, cast, opt_wrap, node_dyn, node_fix, get, set, copy, clone, vector, retain_mov, field_get, field_set, tail_prep, call, par_group, spawn, step, view, restore, fail };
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
fn writeRef(m: *Machine, obj: u64, old: u64, nv: u64) !void {
    if (Pool.containsPtr(&m.rt.types, nv, obj)) return error.InvalidReference;
    Pool.retain(nv);
    if (old != 0) m.activePool().release(&m.rt.types, old);
}
fn cloneVal(m: *Machine, t: TypeId, bits: u64, depth: usize) anyerror!u64 {
    if (depth > 64) return error.StackOverflow;
    const types = &m.rt.types;
    if (!types.isRef(t) or bits == 0 or elu.hostId(bits) != null) return bits;
    const h = Pool.hdr(bits);
    const pl = types.payloadLen(h.ty, h.length);
    const nh = try m.allocObj(h.ty, h.length, pl);
    if (pl > 0) @memcpy(Pool.payload(nh)[0..pl], Pool.payload(h)[0..pl]);
    types.forEachSlot(.ref, h.ty, h.length, Pool.payload(nh), {}, struct {
        fn f(_: void, sl: *u64, _: TypeId) !void {
            Pool.retain(sl.*);
        }
    }.f) catch unreachable;
    errdefer m.activePool().release(types, @intFromPtr(nh));
    try types.forEachSlot(.ref, h.ty, h.length, Pool.payload(nh), .{ m, depth + 1 }, struct {
        fn f(cx: struct { *Machine, usize }, sl: *u64, st: TypeId) !void {
            const old = sl.*;
            sl.* = try cloneVal(cx[0], st, old, cx[1]);
            cx[0].activePool().release(&cx[0].rt.types, old);
        }
    }.f);
    return @intFromPtr(nh);
}
inline fn unpackFlt(bits: u8, raw: u64) f64 {
    return if (bits == 32) @as(f32, @bitCast(@as(u32, @truncate(raw)))) else @bitCast(raw);
}
inline fn packFlt(bits: u8, v: f64) u64 {
    return if (bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(v)))) else @bitCast(v);
}
inline fn applyFltOp(comptime T: type, op: emit.Op, a: T, b: T) T {
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
        else => unreachable,
    };
}
fn evalBin(types: *const ty.Table, op: emit.Op, t: TypeId, a: u64, b: u64) !u64 {
    const d = types.get(t);
    if (op == .eq and t == ty.BYTES) return @intFromBool(std.mem.eql(u8, Pool.bytes(a), Pool.bytes(b)));
    if (d.kind == .float) {
        const fa = unpackFlt(d.bits, a);
        const fb = unpackFlt(d.bits, b);
        return switch (op) {
            .eq => @intFromBool(fa == fb),
            .lt => @intFromBool(fa < fb),
            .le => @intFromBool(fa <= fb),
            .rem => packFlt(d.bits, @rem(fa, fb)),
            .add, .sub, .mul, .div => packFlt(d.bits, applyFltOp(f64, op, fa, fb)),
            else => error.TypeMismatch,
        };
    }
    if (op == .eq and d.kind == .@"union") {
        const ha = Pool.hdr(a);
        const hb = Pool.hdr(b);
        if (ha.length != hb.length or ha.length >= d.fields.len) return 0;
        return evalBin(types, .eq, d.fields[ha.length].ty, Pool.slots(a)[0], Pool.slots(b)[0]);
    }
    if (op == .eq and d.kind == .opt) {
        if (a == 0 or b == 0) return @intFromBool(a == b);
        return evalBin(types, .eq, d.inner, if (types.isBoxedOpt(t)) Pool.slots(a)[0] else a, if (types.isBoxedOpt(t)) Pool.slots(b)[0] else b);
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
    if (dt == ty.ANY) return m.allocBox(ty.ANY, st, st, raw);
    if (st == ty.ANY) {
        const h = Pool.hdr(raw);
        if (h.length != dt) return error.TypeMismatch;
        const inner = Pool.slots(raw)[0];
        if (types.isRef(dt)) Pool.retain(inner);
        return inner;
    }
    const sd = types.get(st);
    const dd = types.get(dt);
    if (sd.kind == .int and dd.kind == .int) return ty.normScalar(dd, raw);
    if (sd.kind == .bool and dd.kind == .int) return raw & 1;
    if (sd.kind == .int and dd.kind == .bool) return @intFromBool(raw != 0);
    if (sd.kind == .int and dd.kind == .float) return packFlt(dd.bits, if (sd.signed) @floatFromInt(ty.sext(raw, sd.bits)) else @floatFromInt(raw & ty.maskBits(sd.bits)));
    if (sd.kind == .float and dd.kind == .int) {
        const f = unpackFlt(sd.bits, raw);
        if (!std.math.isFinite(f)) return error.InvalidCast;
        if (dd.signed) {
            const lim: f64 = if (dd.bits == 64) 9223372036854775808.0 else @floatFromInt(@as(u64, 1) << @intCast(dd.bits - 1));
            if (f < -lim or f >= lim) return error.InvalidCast;
            return ty.normScalar(dd, @bitCast(@as(i64, @intFromFloat(f))));
        }
        const mx: f64 = if (dd.bits == 64) 18446744073709551616.0 else @floatFromInt(@as(u64, 1) << @intCast(dd.bits));
        return if (f < 0 or f >= mx) error.InvalidCast else ty.normScalar(dd, @as(u64, @intFromFloat(f)));
    }
    return if (sd.kind == .float and dd.kind == .float) packFlt(dd.bits, unpackFlt(sd.bits, raw)) else error.InvalidCast;
}
fn boxAnyConsume(m: *Machine, v: Value) !u64 {
    defer if (m.rt.types.isRef(v.ty)) m.activePool().release(&m.rt.types, v.bits);
    return evalCast(m, v.ty, ty.ANY, v.bits);
}

const ParTaskRes = struct { val: Value = .{ .ty = ty.UNIT, .bits = 0 }, fail_reason: ?[]const u8 = null, fuel_left: u64 = 0, fuel_spent: u64 = 0 };
fn runParTask(parent: *Machine, callee: u64, args: []const Value, fuel: u64, out: *ParTaskRes) void {
    var wm: Machine = .{ .rt = parent.rt, .budget = .{ .backing = parent.rt.gpa, .ctx = undefined, .avail_fn = Machine.availBytes }, .pool = .{ .gpa = parent.rt.gpa }, .allowance = parent.allowance, .fuel = fuel, .grants = 0, .shared_pool = parent.activePool(), .par_depth = parent.par_depth + 1 };
    wm.budget.ctx = @ptrCast(&wm);
    defer {
        out.fuel_left = wm.fuel;
        out.fuel_spent = fuel -| wm.fuel;
        wm.state = .ready;
        wm.deinit();
    }
    const ch = Pool.hdr(callee);
    const lc: u64 = if (ch.length == 0) blk: {
        const lh = wm.activePool().alloc(ch.ty, 0, 8, wm.availHeapBudget()) catch break :blk callee;
        Pool.slots(@intFromPtr(lh))[0] = Pool.slots(callee)[0];
        break :blk @intFromPtr(lh);
    } else callee;
    defer if (lc != callee) wm.activePool().release(&parent.rt.types, lc);
    wm.pushFrame(@ptrFromInt(Pool.slots(lc)[0]), lc, args, elu.NONE_SLOT) catch |e| {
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
fn disjointGroup(types: *const ty.Table, callees: []const u64, fns: []const *const Fn, arg_vals: []const []const Value) bool {
    for (0..fns.len) |i| if (fns[i].mut_mask != 0) for (arg_vals[i], 0..) |ai, pi| if (pi < 32 and (fns[i].mut_mask & (@as(u32, 1) << @intCast(pi))) != 0 and ai.bits != 0) for (0..fns.len) |j| if (j != i) {
        if (Pool.containsPtr(types, callees[j], ai.bits)) return false;
        for (arg_vals[j]) |aj| if (Pool.containsPtr(types, aj.bits, ai.bits)) return false;
    };
    return true;
}
fn parSkip(s: []u64, dst: u16) u32 {
    s[dst] = 1;
    return 0;
}
fn execParGroup(m: *Machine, dst: u16, spec: *const ParGroupSpec) !u32 {
    const k = spec.callees.len;
    const fr = m.topFrame();
    const s = m.slots.items[fr.slots_off..];
    if (k > 8 or m.par_depth >= 3 or m.rt.max_workers == 0) return parSkip(s, dst);
    if (m.settleSlice()) return error.FuelExhausted;
    if (m.quantumLeft() < m.fuel or m.fuel < 2048) return parSkip(s, dst);
    var callees: [8]u64 = undefined;
    var fns: [8]*const Fn = undefined;
    var arg_buf: [8][emit.MAX_ARITY]Value = undefined;
    var arg_slices: [8][]const Value = undefined;
    for (0..k) |i| {
        const c = s[spec.callees[i]];
        if (elu.hostId(c) != null or !Pool.isLive(c)) return parSkip(s, dst);
        callees[i] = c;
        fns[i] = @ptrFromInt(Pool.slots(c)[0]);
        if (fns[i].has_effect) return parSkip(s, dst);
        for (spec.arg_lists[i], 0..) |idx, j| arg_buf[i][j] = .{ .ty = fr.func.slots[idx], .bits = s[idx] };
        arg_slices[i] = arg_buf[i][0..spec.arg_lists[i].len];
    }
    if (!disjointGroup(&m.rt.types, callees[0..k], fns[0..k], arg_slices[0..k]) or m.rt.active_workers.load(.acquire) >= m.rt.max_workers) return parSkip(s, dst);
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
        if (m.cur_slice) |sl| sl.quantum_left -|= res[i].fuel_spent;
    }
    if (m.cur_slice) |sl| sl.sync(m.fuel);
    for (0..k) |i| if (res[i].fail_reason) |r| {
        for (0..k) |j| if (res[j].fail_reason == null and m.rt.types.isRef(res[j].val.ty)) m.activePool().release(&m.rt.types, res[j].val.bits);
        _ = m.fail(r);
        return 2;
    };
    const base = m.topFrame().slots_off;
    for (0..k) |i| m.writeSlot(base + spec.dsts[i], res[i].val.ty, res[i].val.bits);
    m.slots.items[base + dst] = 0;
    return 0;
}

fn simdFlt(comptime T: type, op: emit.Op, dp: [*]u8, ap: [*]const u8, bp: [*]const u8, n: usize) void {
    const W = comptime std.simd.suggestVectorLength(T) orelse 4;
    const d: [*]T = @ptrCast(@alignCast(dp));
    const a: [*]const T = @ptrCast(@alignCast(ap));
    const b: [*]const T = @ptrCast(@alignCast(bp));
    var i: usize = 0;
    while (i + W <= n) : (i += W) d[i..][0..W].* = applyFltOp(@Vector(W, T), op, a[i..][0..W].*, b[i..][0..W].*);
    while (i < n) : (i += 1) d[i] = applyFltOp(T, op, a[i], b[i]);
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
        .field_set => {
            const ps = &Pool.slots(s[dst])[a];
            try writeRef(m, s[dst], ps.*, s[x]);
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
                const is_cl = elu.hostId(callee) == null;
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
        .retain_mov => blk: {
            Pool.retain(s[a]);
            break :blk s[a];
        },
        .field_get => blk: {
            const v = Pool.slots(s[a])[x];
            Pool.retain(v);
            break :blk v;
        },
        .bin => try evalBin(types, @fromBackingInt(@as(u8, @truncate(b))), fr.func.slots[a], s[a], s[x]),
        .bytes => try m.allocBytes(@intCast(x), @as([*]const u8, @ptrFromInt(b))[0..@intCast(c)]),
        .join => blk: {
            const dt = fr.func.slots[dst];
            const dd = types.get(dt);
            const parts: [*]const u16 = @ptrFromInt(b);
            var total: usize = 0;
            for (0..x) |i| total += Pool.hdr(s[parts[i]]).length;
            if (total > std.math.maxInt(u32)) return error.MemoryExhausted;
            const pay_len = types.payloadLen(dt, @intCast(total));
            const h = try m.allocObj(dt, @intCast(total), pay_len);
            const dst_p = Pool.payload(h);
            const bw = types.bitWidth(dd.inner);
            const is_ref = types.isRef(dd.inner);
            if (bw >= 8 and bw % 8 == 0) {
                const esz = bw / 8;
                var off: usize = 0;
                for (0..x) |i| {
                    const ph = Pool.hdr(s[parts[i]]);
                    const n: usize = ph.length;
                    if (n > 0) {
                        const nb = n * esz;
                        const src_p = Pool.payload(ph);
                        @memcpy(dst_p[off .. off + nb], src_p[0..nb]);
                        if (is_ref) {
                            const sl: [*]const u64 = @ptrCast(@alignCast(src_p));
                            for (0..n) |j| Pool.retain(sl[j]);
                        }
                        off += nb;
                    }
                }
            } else {
                var off: usize = 0;
                for (0..x) |i| {
                    const ph = Pool.hdr(s[parts[i]]);
                    const n: usize = ph.length;
                    const src_p = Pool.payload(ph);
                    for (0..n) |j| writeElem(dst_p, bw, off + j, readPacked(types, dd.inner, src_p, j));
                    off += n;
                }
            }
            break :blk @intFromPtr(h);
        },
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
        .clone => try cloneVal(m, fr.func.slots[a], s[a], 0),
        .opt_wrap => try m.allocBox(@intCast(b), if (types.get(@intCast(b)).kind == .@"union") x else 1, fr.func.slots[a], s[a]),
        .node_dyn => blk: {
            if (s[a] > std.math.maxInt(u32)) return error.MemoryExhausted;
            const count: u32 = @intCast(s[a]);
            const dt: TypeId = @intCast(b);
            const et = types.get(dt).inner;
            const bw = types.bitWidth(et);
            if (s[x] != 0) try m.chargeFuel(1 + count / 16);
            const h = try m.allocObj(dt, count, (@as(usize, count) * bw + 7) / 8);
            if (s[x] != 0) {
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
            const et = types.get(h.ty).inner;
            const v = readPacked(types, et, Pool.payload(h), @intCast(s[x]));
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
            const bw = types.bitWidth(et);
            if (types.isRef(et)) try writeRef(m, obj, readElem(Pool.payload(h), bw, @intCast(idx)), nv);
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
                if (is_ref) try writeRef(m, dst_o, readElem(dp, bw, @intCast(doff + i)), v);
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
            try simdVec(types, @fromBackingInt(@as(u8, @truncate(c))), types.get(ha.ty).inner, Pool.payload(hd), Pool.payload(ha), Pool.payload(hb), ha.length);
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
            var sv: u64 = 0;
            errdefer if (sv != 0) m.activePool().release(types, sv);
            const sname: []const u8 = switch (st) {
                .ready => "ready",
                .yield => "yield",
                .failed => |fi| fblk: {
                    sv = try boxAnyConsume(m, .{ .ty = ty.BYTES, .bits = try m.allocBytes(ty.BYTES, fi.reason) });
                    m.reclaimHandle(s[a]);
                    break :fblk "failed";
                },
                .done => |dv| dblk: {
                    if (dv.ty == ty.HANDLE) return error.UnserializableValue;
                    const gbytes = try graph.view(alloc, ch, dv, .{ .payer = m });
                    defer alloc.free(gbytes);
                    sv = try boxAnyConsume(m, try graph.restore(m, gbytes));
                    m.reclaimHandle(s[a]);
                    break :dblk "done";
                },
            };
            if (sv == 0) sv = try evalCast(m, ty.UNIT, ty.ANY, 0);
            const sym = try m.rt.internSymbol(sname);
            const nh = try m.allocObj(@intCast(b), 2, 16);
            Pool.slots(@intFromPtr(nh))[0] = sym;
            Pool.slots(@intFromPtr(nh))[1] = sv;
            break :blk @intFromPtr(nh);
        },
        .view => blk: {
            const gbytes = try graph.view(m.allocator(), m, .{ .ty = fr.func.slots[a], .bits = s[a] }, .{ .payer = m });
            defer m.allocator().free(gbytes);
            break :blk try m.allocBytes(fr.func.slots[dst], gbytes);
        },
        .restore => blk: {
            const v = try graph.restoreKind(m, Pool.bytes(s[a]), if (b == ty.HANDLE) 1 else if (b == ty.ANY) null else 0);
            if (b == ty.ANY) break :blk try boxAnyConsume(m, v);
            if (v.ty != b) {
                if (types.isRef(v.ty)) m.activePool().release(types, v.bits);
                return error.TypeMismatch;
            }
            break :blk v.bits;
        },
        else => unreachable,
    };
    m.writeSlot(base + dst, fr.func.slots[dst], val);
    return 0;
}
