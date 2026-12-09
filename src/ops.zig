const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const emit = @import("emit.zig");
const heap = @import("heap.zig");
const mach = @import("machine.zig");
const graph = @import("graph.zig");
const comp = @import("compile.zig");

const TypeId = ty.TypeId;
const Op = emit.Op;
const Arena = heap.Arena;

pub const OpError = error{ DivByZero, IntOverflow, ShiftOutOfRange, OutOfBounds, TypeMismatch, InvalidUtf8, InvalidCast, LengthMismatch };
pub const Tag = enum(u8) { bin, bytes, load_cap, load_self, closure, cast, opt_wrap, node_dyn, node_fix, get, set, copy, vector, call, spawn, step, view, restore, fail };
pub const Hdr = packed struct(u64) { tag: Tag, dst: u16, a: u16, x: u16, _pad: u8 = 0 };
comptime {
    std.debug.assert(@sizeOf(Hdr) == 8 and @bitSizeOf(Hdr) == 64);
}

pub fn pack(tag: Tag, dst: u16, a: u16, x: u16) u64 {
    return @bitCast(Hdr{ .tag = tag, .dst = dst, .a = a, .x = x });
}
fn maskBits(bits: u8) u64 {
    return if (bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
}
fn sext(raw: u64, bits: u8) i64 {
    return if (bits >= 64) @bitCast(raw) else @as(i64, @bitCast(raw << @intCast(64 - bits))) >> @intCast(64 - bits);
}
fn toF64(bits: u8, raw: u64) f64 {
    return if (bits == 32) @as(f32, @bitCast(@as(u32, @truncate(raw)))) else @bitCast(raw);
}
fn fromF64(bits: u8, f: f64) u64 {
    return if (bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(f)))) else @bitCast(f);
}

fn evalFloat(comptime F: type, op: Op, a: F, b: F) OpError!u64 {
    const U = if (F == f32) u32 else u64;
    const r: F = switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
        .eq => return @intFromBool(a == b),
        .lt => return @intFromBool(a < b),
        .le => return @intFromBool(a <= b),
        else => return error.TypeMismatch,
    };
    return if (std.math.isNan(r)) (if (F == f32) @as(u64, 0x7fc0_0000) else 0x7ff8_0000_0000_0000) else @as(U, @bitCast(r));
}

pub fn evaluate(types: *const ty.Table, op: Op, t: TypeId, a_raw: u64, b_raw: u64) OpError!u64 {
    const d = types.descs.items[t];
    if (d.kind == .int) {
        const m = maskBits(d.bits);
        const au = a_raw & m;
        const bu = b_raw & m;
        const as = sext(au, d.bits);
        const bs = sext(bu, d.bits);
        const res: u64 = switch (op) {
            .eq => return @intFromBool(au == bu),
            .lt => return @intFromBool(if (d.signed) as < bs else au < bu),
            .le => return @intFromBool(if (d.signed) as <= bs else au <= bu),
            .band => au & bu,
            .bor => au | bu,
            .bxor => au ^ bu,
            .add => au +% bu,
            .sub => au -% bu,
            .mul => au *% bu,
            .shl => if (bu >= d.bits) return error.ShiftOutOfRange else au << @intCast(bu),
            .shr => if (bu >= d.bits) return error.ShiftOutOfRange else if (d.signed) @bitCast(as >> @intCast(bu)) else au >> @intCast(bu),
            .div, .rem => blk: {
                if (bu == 0) return error.DivByZero;
                if (d.signed) {
                    const min_v: i64 = if (d.bits >= 64) std.math.minInt(i64) else -(@as(i64, 1) << @intCast(d.bits - 1));
                    if (as == min_v and bs == -1) return error.IntOverflow;
                    break :blk @bitCast(if (op == .div) @divTrunc(as, bs) else @rem(as, bs));
                }
                break :blk if (op == .div) @divTrunc(au, bu) else @rem(au, bu);
            },
        };
        return ty.normScalar(d, res);
    }
    if (d.kind == .float) return if (d.bits == 32) evalFloat(f32, op, @bitCast(@as(u32, @truncate(a_raw))), @bitCast(@as(u32, @truncate(b_raw)))) else evalFloat(f64, op, @bitCast(a_raw), @bitCast(b_raw));
    if (op == .eq and t == ty.TEXT) return @intFromBool(std.mem.eql(u8, Arena.bytes(a_raw), Arena.bytes(b_raw)));
    return if (op == .eq) @intFromBool(a_raw == b_raw) else error.TypeMismatch;
}

pub fn packInt(dd: ty.Desc, v: i128) OpError!u64 {
    if (dd.signed) {
        const lim: i128 = @as(i128, 1) << @intCast(dd.bits - 1);
        return if (v < -lim or v >= lim) error.InvalidCast else @bitCast(@as(i64, @intCast(v)));
    }
    return if (v < 0 or v >= (@as(i128, 1) << @intCast(dd.bits))) error.InvalidCast else @intCast(v);
}

fn convert(types: *const ty.Table, dst_t: TypeId, src_t: TypeId, raw: u64) OpError!u64 {
    const dd = types.descs.items[dst_t];
    const sd = types.descs.items[src_t];
    if (sd.kind == .int and dd.kind == .int) return packInt(dd, if (sd.signed) sext(raw, sd.bits) else @intCast(raw & maskBits(sd.bits)));
    if (sd.kind == .int and dd.kind == .float) return fromF64(dd.bits, if (sd.signed) @floatFromInt(sext(raw, sd.bits)) else @floatFromInt(raw & maskBits(sd.bits)));
    if (sd.kind == .float and dd.kind == .int) {
        const f = toF64(sd.bits, raw);
        if (!std.math.isFinite(f)) return error.InvalidCast;
        const tr = @trunc(f);
        return if (tr < -9223372036854775808.0 or tr >= 18446744073709551616.0) error.InvalidCast else packInt(dd, @intFromFloat(tr));
    }
    if (sd.kind == .float and dd.kind == .float) return if (sd.bits == dd.bits) ty.normScalar(dd, raw) else fromF64(dd.bits, toF64(sd.bits, raw));
    return error.InvalidCast;
}

fn packedOp(comptime write: bool, types: *const ty.Table, elem_ty: TypeId, pay: if (write) [*]u8 else [*]const u8, idx: usize, val: u64) u64 {
    const bw = types.bitWidth(elem_ty);
    const raw: u64 = switch (bw) {
        0 => return 0,
        8 => if (write) blk: {
            pay[idx] = @truncate(val);
            break :blk 0;
        } else pay[idx],
        16 => if (write) blk: {
            std.mem.writeInt(u16, pay[idx * 2 ..][0..2], @truncate(val), .little);
            break :blk 0;
        } else std.mem.readInt(u16, pay[idx * 2 ..][0..2], .little),
        32 => if (write) blk: {
            std.mem.writeInt(u32, pay[idx * 4 ..][0..4], @truncate(val), .little);
            break :blk 0;
        } else std.mem.readInt(u32, pay[idx * 4 ..][0..4], .little),
        64 => if (write) blk: {
            std.mem.writeInt(u64, pay[idx * 8 ..][0..8], val, .little);
            break :blk 0;
        } else std.mem.readInt(u64, pay[idx * 8 ..][0..8], .little),
        else => blk: {
            const bo = idx * bw;
            var acc: u64 = 0;
            for (0..bw) |k| {
                const bi = (bo + k) >> 3;
                const sh: u3 = @intCast((bo + k) & 7);
                if (write) {
                    if (((val >> @intCast(k)) & 1) != 0) pay[bi] |= @as(u8, 1) << sh else pay[bi] &= ~(@as(u8, 1) << sh);
                } else acc |= @as(u64, (pay[bi] >> sh) & 1) << @intCast(k);
            }
            break :blk acc;
        },
    };
    return if (write) 0 else ty.normScalar(types.descs.items[elem_ty], raw);
}
pub fn readPacked(types: *const ty.Table, elem_ty: TypeId, pay: [*]const u8, idx: usize) u64 {
    return packedOp(false, types, elem_ty, pay, idx, 0);
}
pub fn writePacked(types: *const ty.Table, elem_ty: TypeId, pay: [*]u8, idx: usize, val: u64) void {
    _ = packedOp(true, types, elem_ty, pay, idx, val);
}

inline fn applyVecOp(comptime T: type, op: Op, a: anytype, b: anytype) OpError!@TypeOf(a) {
    const is_f = @typeInfo(T) == .float;
    return switch (op) {
        .add => if (is_f) a + b else a +% b,
        .sub => if (is_f) a - b else a -% b,
        .mul => if (is_f) a * b else a *% b,
        .div => if (is_f) a / b else if (@typeInfo(@TypeOf(a)) == .vector) unreachable else blk: {
            if (b == 0) return error.DivByZero;
            if (@typeInfo(T).int.signedness == .signed and a == std.math.minInt(T) and b == -1) return error.IntOverflow;
            break :blk @divTrunc(a, b);
        },
        else => error.TypeMismatch,
    };
}

fn vecK(comptime T: type, op: Op, dp: [*]u8, ap: [*]const u8, bp: [*]const u8, n: usize) OpError!void {
    const W = comptime std.simd.suggestVectorLength(T) orelse 4;
    const d: [*]T = @ptrCast(@alignCast(dp));
    const a: [*]const T = @ptrCast(@alignCast(ap));
    const b: [*]const T = @ptrCast(@alignCast(bp));
    var i: usize = 0;
    if (@typeInfo(T) == .float or op != .div) while (i + W <= n) : (i += W) {
        d[i..][0..W].* = try applyVecOp(T, op, @as(@Vector(W, T), a[i..][0..W].*), @as(@Vector(W, T), b[i..][0..W].*));
    };
    while (i < n) : (i += 1) d[i] = try applyVecOp(T, op, a[i], b[i]);
}

pub fn rtOp(ctx: *emit.ExecCtx, hdr: u64, b: u64, c: u64) callconv(.c) u32 {
    const m: *mach.Machine = @ptrCast(@alignCast(ctx.machine));
    const h: Hdr = @bitCast(hdr);
    const saved_roots = m.temp_roots.items.len;
    const rc = execRt(m, ctx, h.tag, h.dst, h.a, h.x, b, c) catch |e| {
        m.popRoots(saved_roots);
        _ = m.fail(@errorName(e));
        return 2;
    };
    std.debug.assert(m.temp_roots.items.len == saved_roots);
    return rc;
}

fn execRt(m: *mach.Machine, ctx: *emit.ExecCtx, tag: Tag, dst: u16, a: u16, x: u16, b: u64, c: u64) !u32 {
    return switch (tag) {
        .call, .fail, .spawn, .step, .view, .restore => execControlOp(m, ctx, tag, dst, a, x, b, c),
        else => blk: {
            const val = try execValueOp(m, tag, a, x, b, c);
            m.slots.items[m.topFrame().slots_off + dst] = val;
            break :blk 0;
        },
    };
}

fn execValueOp(m: *mach.Machine, tag: Tag, a: u16, x: u16, b: u64, c: u64) !u64 {
    const types = &m.rt.types;
    const fr = m.topFrame();
    const s = m.slots.items[fr.slots_off..];
    return switch (tag) {
        .bin => blk: {
            const st = fr.func.slots[a];
            if (st == ty.TEXT) try m.chargeFuel(@min(Arena.hdr(s[a]).length, Arena.hdr(s[x]).length) / 64);
            break :blk try evaluate(types, @fromBackingInt(@intCast(@as(u8, @truncate(b)))), st, s[a], s[x]);
        },
        .bytes => blk: {
            if (c > std.math.maxInt(u32) or c > m.availHeapBudget()) return error.MemoryExhausted;
            try m.chargeFuel(c / 64);
            break :blk try m.allocBytes(x, @as([*]const u8, @ptrFromInt(b))[0..@intCast(c)]);
        },
        .load_cap => Arena.slots(fr.closure)[1 + a],
        .load_self => if (fr.closure != 0) fr.closure else try m.allocClosure(fr.func, &.{}),
        .closure => blk: {
            var caps: [emit.MAX_ARITY]u64 = undefined;
            if (x > 0) for (0..x) |i| {
                caps[i] = s[@as([*]const u16, @ptrFromInt(c))[i]];
            };
            break :blk try m.allocClosure(@ptrFromInt(b), caps[0..x]);
        },
        .opt_wrap => try m.allocBox(@truncate(b), 0, types.descs.items[@truncate(b)].inner, s[a]),
        .cast => blk: {
            const dt: TypeId = @truncate(b);
            const st = fr.func.slots[a];
            const v = s[a];
            if (x != 0) break :blk if (types.isRef(dt) or types.isRef(st)) return error.InvalidCast else ty.normScalar(types.descs.items[dt], v);
            if (dt == ty.ANY) break :blk try m.allocBox(ty.ANY, st, st, v);
            if (st == ty.ANY) break :blk if (Arena.hdr(v).length == dt) Arena.slots(v)[0] else return error.InvalidCast;
            if (dt == ty.TEXT and st == ty.SYMBOL) break :blk try m.allocBytes(ty.TEXT, m.rt.symbols.items[@intCast(v)]);
            if (dt == ty.TEXT and types.descs.items[st].kind == .fn_type) break :blk try m.allocBytes(ty.TEXT, if (elu.hostId(v)) |hid| m.rt.hosts.items[hid].name else @as(*const emit.Fn, @ptrFromInt(Arena.slots(v)[0])).src);
            if (dt == ty.TEXT and st == ty.HANDLE) break :blk try m.allocBytes(ty.TEXT, if (m.getChild(v)) |ch| (if (ch.entry_unit) |eu| eu.root_src else return error.InvalidCast) else return error.InvalidCast);
            if (dt == ty.SYMBOL and st == ty.TEXT) {
                var tx = m.beginMetaTx();
                defer tx.rollback();
                const sid = try m.rt.internSymbol(Arena.bytes(v));
                try tx.commit();
                break :blk sid;
            }
            if ((dt == ty.TEXT and types.isVec(st) and types.descs.items[st].inner == ty.U8) or (st == ty.TEXT and types.isVec(dt) and types.descs.items[dt].inner == ty.U8)) {
                const bs = Arena.bytes(v);
                try m.chargeFuel(bs.len / 64);
                break :blk try m.allocBytes(dt, bs);
            }
            break :blk try convert(types, dt, st, v);
        },
        .node_dyn => blk: {
            const dt: TypeId = @truncate(b);
            if (s[a] > std.math.maxInt(u32)) return error.MemoryExhausted;
            const n: usize = @intCast(s[a]);
            const plen = types.payloadLen(dt, @intCast(n));
            if (plen > m.availHeapBudget()) return error.MemoryExhausted;
            try m.chargeFuel(n / 8);
            const h = try m.allocObj(dt, @intCast(n), plen);
            if (x != emit.NONE) for (0..n) |i| writePacked(types, types.descs.items[dt].inner, Arena.payload(h), i, m.slots.items[m.topFrame().slots_off + x]);
            break :blk @intFromPtr(h);
        },
        .node_fix => blk: {
            const p = @intFromPtr(try m.allocObj(@truncate(b), x, @as(usize, x) * 8));
            const fs = m.slots.items[m.topFrame().slots_off..];
            for (0..x) |i| Arena.slots(p)[i] = fs[@as([*]const u16, @ptrFromInt(c))[i]];
            break :blk p;
        },
        .get => blk: {
            const h = Arena.hdr(s[a]);
            if (s[x] >= h.length) return error.OutOfBounds;
            const hd = types.descs.items[h.ty];
            break :blk readPacked(types, if (hd.kind == .node) hd.inner else ty.U8, Arena.payload(h), @intCast(s[x]));
        },
        .set => blk: {
            const h = Arena.hdr(s[a]);
            const idx = s[@as(u16, @truncate(b))];
            if (idx >= h.length) return error.OutOfBounds;
            writePacked(types, types.descs.items[h.ty].inner, Arena.payload(h), @intCast(idx), s[x]);
            break :blk s[a];
        },
        .copy => blk: {
            const av: [*]const u16 = @ptrFromInt(b);
            const dh = Arena.hdr(s[av[0]]);
            const sh = Arena.hdr(s[av[2]]);
            const di: usize = @intCast(s[av[1]]);
            const si: usize = @intCast(s[av[3]]);
            const n: usize = @intCast(s[av[4]]);
            if (di > dh.length or n > dh.length - di or si > sh.length or n > sh.length - si) return error.OutOfBounds;
            try m.chargeFuel(n / 8);
            const elem = types.descs.items[dh.ty].inner;
            const bw = types.bitWidth(elem);
            if (bw == 8 or bw == 16 or bw == 32 or bw == 64) {
                const esz = bw / 8;
                const dp = Arena.payload(dh)[di * esz .. (di + n) * esz];
                const sp = Arena.payload(sh)[si * esz .. (si + n) * esz];
                if (@intFromPtr(dp.ptr) < @intFromPtr(sp.ptr)) std.mem.copyForwards(u8, dp, sp) else std.mem.copyBackwards(u8, dp, sp);
            } else for (0..n) |i| {
                const k = if (dh != sh or di < si) i else n - 1 - i;
                writePacked(types, elem, Arena.payload(dh), di + k, readPacked(types, elem, Arena.payload(sh), si + k));
            }
            break :blk @intFromPtr(dh);
        },
        .vector => blk: {
            const vo: Op = @fromBackingInt(@intCast(@as(u8, @truncate(c))));
            const dh = Arena.hdr(s[a]);
            const ah = Arena.hdr(s[x]);
            const bh = Arena.hdr(s[@as(u16, @truncate(b))]);
            if (dh.length != ah.length or ah.length != bh.length) return error.LengthMismatch;
            try m.chargeFuel(dh.length / 8);
            const ed = types.descs.items[types.descs.items[dh.ty].inner];
            const dp = Arena.payload(dh);
            const ap = Arena.payload(ah);
            const bp = Arena.payload(bh);
            if (ed.kind == .float) try (if (ed.bits == 64) vecK(f64, vo, dp, ap, bp, dh.length) else vecK(f32, vo, dp, ap, bp, dh.length)) else if (ed.kind == .int and ed.bits == 64) try (if (ed.signed) vecK(i64, vo, dp, ap, bp, dh.length) else vecK(u64, vo, dp, ap, bp, dh.length)) else if (ed.kind == .int and ed.bits == 32) try (if (ed.signed) vecK(i32, vo, dp, ap, bp, dh.length) else vecK(u32, vo, dp, ap, bp, dh.length)) else return error.TypeMismatch;
            break :blk @intFromPtr(dh);
        },
        .call, .fail, .spawn, .step, .view, .restore => unreachable,
    };
}

fn transferValue(alloc: std.mem.Allocator, src: *mach.Machine, dst: *mach.Machine, dv: mach.Value) !u64 {
    if (dv.ty == ty.HANDLE) return error.UnserializableValue;
    if (dst.rt.types.isRef(dv.ty) and dv.bits != 0) {
        var work: u64 = 0;
        const enc = try graph.viewWithFuel(alloc, src, dv, dst.allowance.fuel, &work);
        defer alloc.free(enc);
        try dst.chargeFuel(work);
        const rv = try graph.restore(alloc, dst, enc);
        return dst.allocBox(ty.ANY, rv.ty, rv.ty, rv.bits);
    }
    return dst.allocBox(ty.ANY, dv.ty, dv.ty, dv.bits);
}

fn execControlOp(m: *mach.Machine, ctx: *emit.ExecCtx, tag: Tag, dst: u16, a: u16, x: u16, b: u64, c: u64) !u32 {
    const types = &m.rt.types;
    const alloc = m.allocator();
    const fr = m.topFrame();
    const s = m.slots.items[fr.slots_off..];
    if (tag == .call) {
        const callee = s[a];
        var vals: [emit.MAX_ARITY]mach.Value = undefined;
        if (x > 0) for (0..x) |i| {
            const idx = @as([*]const u16, @ptrFromInt(b))[i];
            vals[i] = .{ .ty = fr.func.slots[idx], .bits = s[idx] };
        };
        if (c != 0) {
            const popped = m.frames.pop().?;
            m.slots.items.len = popped.slots_off;
            return m.invoke(ctx, callee, vals[0..x], popped.ret_slot, true);
        }
        return m.invoke(ctx, callee, vals[0..x], fr.slots_off + dst, false);
    }
    if (tag == .fail) {
        _ = m.fail(if (a < fr.func.slots.len and fr.func.slots[a] == ty.SYMBOL and s[a] < m.rt.symbols.items.len) m.rt.symbols.items[@intCast(s[a])] else "explicit fail");
        return 2;
    }
    const val: u64 = switch (tag) {
        .spawn => blk: {
            const av: [*]const u16 = @ptrFromInt(b);
            const src_copy = alloc.dupe(u8, Arena.bytes(s[av[0]])) catch return error.MemoryExhausted;
            defer alloc.free(src_copy);
            try m.chargeFuel(10 + src_copy.len / 8);
            var env_graph: []u8 = &.{};
            defer if (env_graph.len > 0) alloc.free(env_graph);
            const et = fr.func.slots[av[1]];
            if (et != ty.UNIT) {
                for (types.descs.items[et].fields) |f| if (f.name.len == 0 or f.ty == ty.HANDLE) return error.TypeMismatch;
                var work: u64 = 0;
                env_graph = try graph.viewWithFuel(alloc, m, .{ .ty = et, .bits = s[av[1]] }, m.allowance.fuel, &work);
                try m.chargeFuel(work);
            }
            var tx = m.beginMetaTx();
            defer tx.rollback();
            const max_unit_bytes: usize = @intCast(@min(s[av[3]], m.allowance.bytes -| m.memUsed()));
            const f = comp.compileWithGrants(m.rt, alloc, src_copy, null, &.{}, 0, if (env_graph.len > 0) .{ .graph = env_graph } else .none, null, max_unit_bytes) catch |e| return if (e == error.OutOfMemory) error.MemoryExhausted else e;
            defer f.unit.release();
            try tx.charge();
            const cid = try m.spawnChild(f, &.{}, .{ .fuel = s[av[2]], .bytes = s[av[3]] }, 0);
            tx.committed = true;
            break :blk cid;
        },
        .step => blk: {
            const ch = m.getChild(s[a]) orelse return error.InvalidCast;
            if (m.settleSlice()) return error.FuelExhausted;
            const before = ch.fuel_used;
            const st = try ch.advance(@min(s[x], m.quantum_left), null);
            m.trimSlice(ch.fuel_used - before);
            var tx = m.beginMetaTx();
            defer tx.rollback();
            const sym = try m.rt.internSymbol(@tagName(st));
            try tx.charge();
            var val_any: u64 = switch (st) {
                .done => |dv| try transferValue(alloc, ch, m, dv),
                else => try m.allocBox(ty.ANY, ty.UNIT, ty.UNIT, 0),
            };
            try tx.commit();
            if (st == .done or st == .failed) m.reclaimHandle(s[a]);
            const rm = try m.pushRoot(&val_any, ty.ANY);
            defer m.popRoots(rm);
            const p = @intFromPtr(try m.allocObj(@truncate(b), 2, 16));
            Arena.slots(p)[0] = sym;
            Arena.slots(p)[1] = val_any;
            break :blk p;
        },
        .view => blk: {
            const vt: TypeId = @truncate(b);
            if (m.settleSlice()) return error.FuelExhausted;
            var work: u64 = 0;
            const enc = if (vt == ty.HANDLE) try graph.viewMachineWithFuel(alloc, m.getChild(s[a]) orelse return error.InvalidCast, m.allowance.fuel, &work) else try graph.viewWithFuel(alloc, m, .{ .ty = vt, .bits = s[a] }, m.allowance.fuel, &work);
            defer alloc.free(enc);
            try m.chargeFuel(work);
            break :blk try m.allocBytes(@truncate(c), enc);
        },
        .restore => blk: {
            const dt: TypeId = @truncate(b);
            const raw = alloc.dupe(u8, Arena.bytes(s[a])) catch return error.MemoryExhausted;
            defer alloc.free(raw);
            try m.chargeFuel(1);
            if (dt == ty.HANDLE) break :blk try graph.restoreMachine(alloc, m, raw);
            var tx = m.beginMetaTx();
            defer tx.rollback();
            const dd = types.descs.items[dt];
            const v = graph.restore(alloc, m, raw) catch |e| if (dd.kind == .opt and e != error.FuelExhausted and e != error.MemoryExhausted) break :blk 0 else return e;
            try tx.charge();
            const out: u64 = if (dt == ty.ANY) try m.allocBox(ty.ANY, v.ty, v.ty, v.bits) else if (v.ty == dt) v.bits else if (dd.kind == .opt) (if (v.ty == dd.inner) (if (types.isBoxedOpt(dt)) try m.allocBox(dt, 0, dd.inner, v.bits) else v.bits) else 0) else return error.TypeMismatch;
            tx.committed = true;
            break :blk out;
        },
        else => unreachable,
    };
    m.slots.items[m.topFrame().slots_off + dst] = val;
    return 0;
}
