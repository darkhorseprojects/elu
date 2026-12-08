const std = @import("std");
const ty = @import("type.zig");
const emit = @import("emit.zig");
const heap = @import("heap.zig");
const mach = @import("machine.zig");
const graph = @import("graph.zig");
const comp = @import("compile.zig");

const TypeId = ty.TypeId;
const Op = emit.Op;
const Arena = heap.Arena;
const ExecCtx = emit.ExecCtx;

pub const OpError = error{ DivByZero, IntOverflow, ShiftOutOfRange, OutOfBounds, TypeMismatch, InvalidUtf8, InvalidCast, LengthMismatch };
pub const Tag = enum(u8) { bin, bytes, load_cap, load_self, closure, cast, opt_wrap, node_dyn, node_fix, get, set, copy, vector, call, spawn, step, view, restore, fail };

fn maskBits(bits: u8) u64 {
    return if (bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
}
fn sext(raw: u64, bits: u8) i64 {
    return if (bits >= 64) @bitCast(raw) else @as(i64, @bitCast(raw << @intCast(64 - bits))) >> @intCast(64 - bits);
}
pub const Hdr = packed struct(u64) { tag: Tag, dst: u16, a: u16, x: u16, _pad: u8 = 0 };
pub fn pack(tag: Tag, dst: u16, a: u16, x: u16) u64 {
    return @bitCast(Hdr{ .tag = tag, .dst = dst, .a = a, .x = x });
}

fn evalInt(comptime I: type, op: Op, a: I, b: I, bits: u8, bu: u64) OpError!u64 {
    return switch (op) {
        .div, .rem => blk: {
            if (b == 0) return error.DivByZero;
            if (I == i64) {
                const min_v: i64 = if (bits >= 64) std.math.minInt(i64) else -(@as(i64, 1) << @intCast(bits - 1));
                if (a == min_v and b == -1) return error.IntOverflow;
            }
            break :blk @bitCast(if (op == .div) @divTrunc(a, b) else @rem(a, b));
        },
        .shr => if (bu >= bits) return error.ShiftOutOfRange else @bitCast(a >> @intCast(bu)),
        .lt => @intFromBool(a < b),
        .le => @intFromBool(a <= b),
        else => error.TypeMismatch,
    };
}

fn evalFloat(comptime F: type, op: Op, a: F, b: F) OpError!u64 {
    const U = if (F == f32) u32 else u64;
    const nan: U = if (F == f32) 0x7fc0_0000 else 0x7ff8_0000_0000_0000;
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
    return if (std.math.isNan(r)) nan else @as(U, @bitCast(r));
}

pub fn evaluate(types: *const ty.Table, op: Op, t: TypeId, a_raw: u64, b_raw: u64) OpError!u64 {
    const d = types.descs.items[t];
    if (d.kind == .int) {
        const m = maskBits(d.bits);
        const au = a_raw & m;
        const bu = b_raw & m;
        const res: u64 = switch (op) {
            .eq => return @intFromBool(au == bu),
            .band => au & bu,
            .bor => au | bu,
            .bxor => au ^ bu,
            .shl => if (bu >= d.bits) return error.ShiftOutOfRange else (au << @intCast(bu)),
            .add => au +% bu,
            .sub => au -% bu,
            .mul => au *% bu,
            else => if (d.signed) try evalInt(i64, op, sext(au, d.bits), sext(bu, d.bits), d.bits, bu) else try evalInt(u64, op, au, bu, d.bits, bu),
        };
        if (op == .lt or op == .le) return res;
        return if (d.signed) @bitCast(sext(res & m, d.bits)) else res & m;
    }
    if (d.kind == .float) return if (d.bits == 32) evalFloat(f32, op, @bitCast(@as(u32, @truncate(a_raw))), @bitCast(@as(u32, @truncate(b_raw)))) else evalFloat(f64, op, @bitCast(a_raw), @bitCast(b_raw));
    if (op == .eq and t == ty.TEXT) return @intFromBool(std.mem.eql(u8, Arena.bytes(a_raw), Arena.bytes(b_raw)));
    return if (op == .eq) @intFromBool(a_raw == b_raw) else error.TypeMismatch;
}

pub fn packInt(dd: ty.Desc, v: i128) OpError!u64 {
    if (dd.signed) {
        const lim: i128 = @as(i128, 1) << @intCast(dd.bits - 1);
        if (v < -lim or v >= lim) return error.InvalidCast;
        return @bitCast(@as(i64, @intCast(v)));
    }
    if (v < 0 or v >= (@as(i128, 1) << @intCast(dd.bits))) return error.InvalidCast;
    return @intCast(v);
}

fn convert(types: *const ty.Table, dst_t: TypeId, src_t: TypeId, raw: u64) OpError!u64 {
    const dd = types.descs.items[dst_t];
    const sd = types.descs.items[src_t];
    if (sd.kind == .int and dd.kind == .int) return packInt(dd, if (sd.signed) sext(raw, sd.bits) else @intCast(raw & maskBits(sd.bits)));
    if (sd.kind == .int and dd.kind == .float) {
        const f: f64 = if (sd.signed) @floatFromInt(sext(raw, sd.bits)) else @floatFromInt(raw & maskBits(sd.bits));
        return if (dd.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(f)))) else @bitCast(f);
    }
    if (sd.kind == .float and dd.kind == .int) {
        const f: f64 = if (sd.bits == 32) @as(f32, @bitCast(@as(u32, @truncate(raw)))) else @as(f64, @bitCast(raw));
        if (!std.math.isFinite(f)) return error.InvalidCast;
        const tr = @trunc(f);
        if (tr < -9223372036854775808.0 or tr >= 18446744073709551616.0) return error.InvalidCast;
        return packInt(dd, @intFromFloat(tr));
    }
    if (sd.kind == .float and dd.kind == .float) {
        if (sd.bits == dd.bits) return raw;
        return if (dd.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(@as(f64, @bitCast(raw)))))) else @bitCast(@as(f64, @as(f32, @bitCast(@as(u32, @truncate(raw))))));
    }
    return error.InvalidCast;
}

pub fn readPacked(types: *const ty.Table, elem_ty: TypeId, pay: [*]const u8, idx: usize) u64 {
    const bw = types.bitWidth(elem_ty);
    const d = types.descs.items[elem_ty];
    const raw: u64 = switch (bw) {
        0 => return 0,
        8 => pay[idx],
        16 => std.mem.readInt(u16, pay[idx * 2 ..][0..2], .little),
        32 => std.mem.readInt(u32, pay[idx * 4 ..][0..4], .little),
        64 => std.mem.readInt(u64, pay[idx * 8 ..][0..8], .little),
        else => blk: {
            const bo = idx * bw;
            var acc: u64 = 0;
            for (0..bw) |k| acc |= @as(u64, (pay[(bo + k) >> 3] >> @intCast((bo + k) & 7)) & 1) << @intCast(k);
            break :blk acc;
        },
    };
    return if (d.kind == .int and d.signed) @bitCast(sext(raw, d.bits)) else raw;
}

pub fn writePacked(types: *const ty.Table, elem_ty: TypeId, pay: [*]u8, idx: usize, val: u64) void {
    const bw = types.bitWidth(elem_ty);
    switch (bw) {
        0 => {},
        8 => pay[idx] = @truncate(val),
        16 => std.mem.writeInt(u16, pay[idx * 2 ..][0..2], @truncate(val), .little),
        32 => std.mem.writeInt(u32, pay[idx * 4 ..][0..4], @truncate(val), .little),
        64 => std.mem.writeInt(u64, pay[idx * 8 ..][0..8], val, .little),
        else => {
            const bo = idx * bw;
            for (0..bw) |k| {
                const bi = (bo + k) >> 3;
                const mask: u8 = @as(u8, 1) << @intCast((bo + k) & 7);
                if (((val >> @intCast(k)) & 1) != 0) pay[bi] |= mask else pay[bi] &= ~mask;
            }
        },
    }
}

fn vecK(comptime T: type, op: Op, dp: [*]u8, ap: [*]const u8, bp: [*]const u8, n: usize) OpError!void {
    const W = comptime std.simd.suggestVectorLength(T) orelse 4;
    const d: [*]T = @ptrCast(@alignCast(dp));
    const a: [*]const T = @ptrCast(@alignCast(ap));
    const b: [*]const T = @ptrCast(@alignCast(bp));
    const is_f = @typeInfo(T) == .float;
    var i: usize = 0;
    if (is_f or op != .div) while (i + W <= n) : (i += W) {
        const va: @Vector(W, T) = a[i..][0..W].*;
        const vb: @Vector(W, T) = b[i..][0..W].*;
        d[i..][0..W].* = switch (op) {
            .add => if (is_f) va + vb else va +% vb,
            .sub => if (is_f) va - vb else va -% vb,
            .mul => if (is_f) va * vb else va *% vb,
            .div => if (is_f) va / vb else unreachable,
            else => unreachable,
        };
    };
    while (i < n) : (i += 1) d[i] = switch (op) {
        .add => if (is_f) a[i] + b[i] else a[i] +% b[i],
        .sub => if (is_f) a[i] - b[i] else a[i] -% b[i],
        .mul => if (is_f) a[i] * b[i] else a[i] *% b[i],
        .div => if (is_f) a[i] / b[i] else (if (b[i] == 0) return error.DivByZero else @divTrunc(a[i], b[i])),
        else => unreachable,
    };
}

pub fn rtOp(ctx: *ExecCtx, hdr: u64, b: u64, c: u64) callconv(.c) u32 {
    const m: *mach.Machine = @ptrCast(@alignCast(ctx.machine));
    const h: Hdr = @bitCast(hdr);
    return execRt(m, ctx, h.tag, h.dst, h.a, h.x, b, c) catch |e| {
        _ = m.fail(@errorName(e));
        return 2;
    };
}

fn curSlots(m: *mach.Machine) []u64 {
    return m.slots.items[m.topFrame().slots_off..];
}
fn boxOpt(m: *mach.Machine, dt: TypeId, bits: u64) !u64 {
    const h = try m.allocObj(dt, 0, 8);
    Arena.slots(@intFromPtr(h))[0] = bits;
    return @intFromPtr(h);
}
fn execRt(m: *mach.Machine, ctx: *ExecCtx, tag: Tag, dst: u16, a: u16, x: u16, b: u64, c: u64) !u32 {
    const types = &m.rt.types;
    const fr = m.topFrame();
    const s = m.slots.items[fr.slots_off..];
    if (tag == .call) {
        var vals: [emit.MAX_ARITY]mach.Value = undefined;
        if (x > 0) {
            const as: [*]const u16 = @ptrFromInt(b);
            for (0..x) |i| vals[i] = .{ .ty = fr.func.slots[as[i]], .bits = s[as[i]] };
        }
        if (c != 0) {
            const popped = m.frames.pop().?;
            m.slots.items.len = popped.slots_off;
            return m.invoke(ctx, s[a], vals[0..x], popped.ret_slot);
        }
        return m.invoke(ctx, s[a], vals[0..x], fr.slots_off + dst);
    }
    if (tag == .fail) {
        const msg = if (a < fr.func.slots.len and fr.func.slots[a] == ty.SYMBOL and s[a] < m.rt.symbols.items.len) m.rt.symbols.items[@intCast(s[a])] else "explicit fail";
        _ = m.fail(msg);
        return 2;
    }
    const val: u64 = switch (tag) {
        .bin => try evaluate(types, @fromBackingInt(@intCast(@as(u8, @truncate(b)))), fr.func.slots[a], s[a], s[x]),
        .bytes => if (c > std.math.maxInt(u32) or c > m.allowance.bytes) return error.MemoryExhausted else try m.allocBytes(x, @as([*]const u8, @ptrFromInt(b))[0..@intCast(c)]),
        .load_cap => Arena.slots(fr.closure)[1 + a],
        .load_self => if (fr.closure != 0) fr.closure else try m.allocClosure(fr.func, &.{}),
        .closure => blk: {
            var caps: [emit.MAX_ARITY]u64 = undefined;
            if (x > 0) {
                const cs: [*]const u16 = @ptrFromInt(c);
                for (0..x) |i| caps[i] = s[cs[i]];
            }
            break :blk try m.allocClosure(@ptrFromInt(b), caps[0..x]);
        },
        .opt_wrap => try boxOpt(m, @truncate(b), s[a]),
        .cast => blk: {
            const dt: TypeId = @truncate(b);
            const st = fr.func.slots[a];
            const v = s[a];
            if (x != 0) {
                if (types.isRef(dt) or types.isRef(st)) return error.InvalidCast;
                break :blk v;
            }
            if (dt == ty.ANY) break :blk try m.allocAny(st, v);
            if (st == ty.ANY) {
                if (Arena.hdr(v).length != dt) return error.InvalidCast;
                break :blk Arena.slots(v)[0];
            }
            if (dt == ty.TEXT and st == ty.SYMBOL) break :blk try m.allocBytes(ty.TEXT, m.rt.symbols.items[@intCast(v)]);
            if (dt == ty.TEXT and types.descs.items[st].kind == .fn_type) {
                if ((v & 0x8000_0000_0000_0000) != 0) break :blk try m.allocBytes(ty.TEXT, m.rt.hosts.items[@intCast(v & 0x7fff_ffff)].name);
                const fp: *const emit.Fn = @ptrFromInt(Arena.slots(v)[0]);
                break :blk try m.allocBytes(ty.TEXT, fp.src);
            }
            if (dt == ty.SYMBOL and st == ty.TEXT) break :blk try m.rt.internSymbol(Arena.bytes(v));
            if (dt == ty.TEXT and types.isVec(st) and types.descs.items[st].inner == ty.U8) {
                const bs = Arena.bytes(v);
                if (!std.unicode.utf8ValidateSlice(bs)) return error.InvalidUtf8;
                break :blk try m.allocBytes(ty.TEXT, bs);
            }
            if (st == ty.TEXT and types.isVec(dt) and types.descs.items[dt].inner == ty.U8) break :blk try m.allocBytes(dt, Arena.bytes(v));
            break :blk try convert(types, dt, st, v);
        },
        .node_dyn => blk: {
            const dt: TypeId = @truncate(b);
            if (s[a] > std.math.maxInt(u32)) return error.MemoryExhausted;
            const n: usize = @intCast(s[a]);
            const plen = types.payloadLen(dt, @intCast(n));
            if (plen > m.allowance.bytes) return error.MemoryExhausted;
            const h = try m.allocObj(dt, @intCast(n), plen);
            if (x != emit.NONE) {
                const iv = curSlots(m)[x];
                const p = Arena.payload(h);
                const inner = types.descs.items[dt].inner;
                for (0..n) |i| writePacked(types, inner, p, i, iv);
            }
            break :blk @intFromPtr(h);
        },
        .node_fix => blk: {
            const p = @intFromPtr(try m.allocObj(@truncate(b), x, @as(usize, x) * 8));
            const sl = Arena.slots(p);
            const fs = curSlots(m);
            const vs: [*]const u16 = @ptrFromInt(c);
            for (0..x) |i| sl[i] = fs[vs[i]];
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
            const di: usize = @intCast(s[av[1]]);
            const sh = Arena.hdr(s[av[2]]);
            const si: usize = @intCast(s[av[3]]);
            const n: usize = @intCast(s[av[4]]);
            if (di > dh.length or n > dh.length - di or si > sh.length or n > sh.length - si) return error.OutOfBounds;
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
            const ed = types.descs.items[types.descs.items[dh.ty].inner];
            const dp = Arena.payload(dh);
            const ap = Arena.payload(ah);
            const bp = Arena.payload(bh);
            if (ed.kind == .float) try (if (ed.bits == 64) vecK(f64, vo, dp, ap, bp, dh.length) else vecK(f32, vo, dp, ap, bp, dh.length)) else if (ed.kind == .int and ed.bits == 64) try (if (ed.signed) vecK(i64, vo, dp, ap, bp, dh.length) else vecK(u64, vo, dp, ap, bp, dh.length)) else if (ed.kind == .int and ed.bits == 32) try (if (ed.signed) vecK(i32, vo, dp, ap, bp, dh.length) else vecK(u32, vo, dp, ap, bp, dh.length)) else return error.TypeMismatch;
            break :blk @intFromPtr(dh);
        },
        .spawn => blk: {
            const av: [*]const u16 = @ptrFromInt(b);
            var binds: [emit.MAX_ARITY]comp.Binding = undefined;
            var nb: usize = 0;
            const ev = av[1];
            var graph_bufs: [emit.MAX_ARITY]?[]u8 = @splat(null);
            defer for (graph_bufs) |gb| if (gb) |g| m.rt.gpa.free(g);
            if (fr.func.slots[ev] != ty.UNIT) {
                if (!types.isRef(fr.func.slots[ev]) or s[ev] == 0) return error.TypeMismatch;
                const ed = types.descs.items[Arena.hdr(s[ev]).ty];
                if (ed.kind != .node or ed.fields.len == 0 or ed.fields.len > emit.MAX_ARITY) return error.TypeMismatch;
                const esl = Arena.slots(s[ev]);
                for (ed.fields, 0..) |f, i| {
                    if (f.name.len == 0 or f.ty == ty.HANDLE) return error.TypeMismatch;
                    if (f.ty == ty.TEXT) {
                        binds[nb] = .{ .name = f.name, .ty = f.ty, .val = .{ .bytes = Arena.bytes(esl[i]) } };
                    } else if (types.isRef(f.ty)) {
                        const enc = try graph.view(m.rt.gpa, m, .{ .ty = f.ty, .bits = esl[i] });
                        graph_bufs[nb] = enc;
                        binds[nb] = .{ .name = f.name, .ty = f.ty, .val = .{ .graph = enc } };
                    } else {
                        binds[nb] = .{ .name = f.name, .ty = f.ty, .val = .{ .bits = esl[i] } };
                    }
                    nb += 1;
                }
            }
            const f = try comp.compileWithGrants(m.rt, Arena.bytes(s[av[0]]), null, binds[0..nb], 0);
            break :blk try m.spawnChild(f, &.{}, .{ .fuel = s[av[2]], .bytes = s[av[3]] }, 0);
        },
        .step => blk: {
            const ch = m.getChild(s[a]) orelse return error.InvalidCast;
            const st = try ch.advance(s[x], null);
            const sym = try m.rt.internSymbol(switch (st) {
                .ready => "ready",
                .done => "done",
                .failed => "failed",
                .pending => "pending",
            });
            const val_any: u64 = switch (st) {
                .done => |dv| if (types.isRef(dv.ty) and dv.bits != 0) b2: {
                    const enc = try graph.view(m.rt.gpa, ch, dv);
                    defer m.rt.gpa.free(enc);
                    const rv = try graph.restore(m.rt.gpa, m, enc);
                    break :b2 try m.allocAny(rv.ty, rv.bits);
                } else try m.allocAny(dv.ty, dv.bits),
                else => try m.allocAny(ty.UNIT, 0),
            };
            const p = @intFromPtr(try m.allocObj(@truncate(b), 2, 16));
            Arena.slots(p)[0] = sym;
            Arena.slots(p)[1] = val_any;
            break :blk p;
        },
        .view => blk: {
            const vt: TypeId = @truncate(b);
            const enc = if (vt == ty.HANDLE) b2: {
                const ch = m.getChild(s[a]) orelse return error.InvalidCast;
                break :b2 try graph.viewMachine(m.rt.gpa, ch);
            } else try graph.view(m.rt.gpa, m, .{ .ty = vt, .bits = s[a] });
            defer m.rt.gpa.free(enc);
            break :blk try m.allocBytes(@truncate(c), enc);
        },
        .restore => blk: {
            const dt: TypeId = @truncate(b);
            if (dt == ty.HANDLE) break :blk try graph.restoreMachine(m.rt.gpa, m, Arena.bytes(s[a]));
            const dd = types.descs.items[dt];
            if (dd.kind == .opt) {
                const v = graph.restore(m.rt.gpa, m, Arena.bytes(s[a])) catch break :blk 0;
                if (v.ty == dt) break :blk v.bits;
                if (v.ty != dd.inner) break :blk 0;
                if (types.isRef(dd.inner)) break :blk v.bits;
                break :blk try boxOpt(m, dt, v.bits);
            }
            const v = try graph.restore(m.rt.gpa, m, Arena.bytes(s[a]));
            if (dt == ty.ANY) break :blk try m.allocAny(v.ty, v.bits);
            if (v.ty != dt) return error.TypeMismatch;
            break :blk v.bits;
        },
        .call, .fail => unreachable,
    };
    curSlots(m)[dst] = val;
    return 0;
}
