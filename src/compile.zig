const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const emit = @import("emit.zig");
const ops = @import("ops.zig");

const TypeId = ty.TypeId;
const Fn = emit.Fn;
const NONE = emit.NONE;
const MAX_ARITY = emit.MAX_ARITY;
const MAX_COMPILE_DEPTH: usize = 128;

pub const CompileError = error{ SyntaxError, UnboundIdentifier, TypeMismatch, ArityMismatch, InvalidForm, InvalidType, AuthorityDenied, OutOfMemory };
pub const Binding = struct {
    name: []const u8,
    ty: TypeId,
    val: union(enum) { bits: u64, bytes: []const u8, graph: []const u8 } = .{ .bits = 0 },
};

const TokKind = enum { lbrack, rbrack, ident, sym, str, raw, int, flt, eof };
const Tok = struct { kind: TokKind, text: []const u8 };

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    fn peek(self: *Lexer) Tok {
        const p = self.pos;
        const t = self.next();
        self.pos = p;
        return t;
    }
    fn expect(self: *Lexer, k: TokKind) CompileError!Tok {
        const t = self.next();
        return if (t.kind == k) t else error.SyntaxError;
    }
    fn lineCol(self: *const Lexer) struct { u32, u32 } {
        const pre = self.src[0..@min(self.pos, self.src.len)];
        const ln: u32 = @intCast(std.mem.count(u8, pre, "\n") + 1);
        const col: u32 = @intCast(if (std.mem.lastIndexOfScalar(u8, pre, '\n')) |nl| pre.len - nl else pre.len + 1);
        return .{ ln, col };
    }
    fn captureForm(self: *Lexer) CompileError![]const u8 {
        const f = self.next();
        if (f.kind == .eof or f.kind == .rbrack) return error.SyntaxError;
        if (f.kind != .lbrack) return f.text;
        const start = @intFromPtr(f.text.ptr) - @intFromPtr(self.src.ptr);
        var depth: usize = 1;
        var end = start + f.text.len;
        while (depth > 0) {
            const t = self.next();
            if (t.kind == .eof) return error.SyntaxError;
            if (t.kind == .lbrack) {
                depth += 1;
                if (depth > MAX_COMPILE_DEPTH) return error.SyntaxError;
            } else if (t.kind == .rbrack) depth -= 1;
            end = @intFromPtr(t.text.ptr) - @intFromPtr(self.src.ptr) + t.text.len;
        }
        return self.src[start..end];
    }
    fn next(self: *Lexer) Tok {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') self.pos += 1 else if (c == '#') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            } else break;
        }
        if (self.pos >= self.src.len) return .{ .kind = .eof, .text = "" };
        const s = self.pos;
        const c = self.src[self.pos];
        if (c == '[' or c == ']') {
            self.pos += 1;
            return .{ .kind = if (c == '[') .lbrack else .rbrack, .text = self.src[s..self.pos] };
        }
        if (c == '"') {
            self.pos += 1;
            while (self.pos < self.src.len and self.src[self.pos] != '"') {
                if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) self.pos += 1;
                self.pos += 1;
            }
            if (self.pos < self.src.len) self.pos += 1;
            return .{ .kind = .str, .text = self.src[s..self.pos] };
        }
        if (c == '`') {
            var nq: usize = 0;
            while (self.pos < self.src.len and self.src[self.pos] == '`') : (nq += 1) self.pos += 1;
            var run: usize = 0;
            while (self.pos < self.src.len) : (self.pos += 1) {
                if (self.src[self.pos] == '`') {
                    run += 1;
                    if (run == nq) {
                        self.pos += 1;
                        break;
                    }
                } else run = 0;
            }
            return .{ .kind = .raw, .text = self.src[s..self.pos] };
        }
        while (self.pos < self.src.len and std.mem.indexOfScalar(u8, " \t\r\n[]#\"`", self.src[self.pos]) == null) self.pos += 1;
        const txt = self.src[s..self.pos];
        if (txt[0] == ':') return .{ .kind = .sym, .text = txt[1..] };
        const d0 = if (txt[0] == '-' and txt.len > 1) txt[1] else txt[0];
        if (d0 >= '0' and d0 <= '9') return .{ .kind = if (std.mem.indexOfAny(u8, txt, ".eE") != null and !(txt.len > 2 and txt[0] == '0' and (txt[1] == 'x' or txt[1] == 'X'))) .flt else .int, .text = txt };
        return .{ .kind = .ident, .text = txt };
    }
};

const bin_ops = std.StaticStringMap(emit.Op).initComptime(.{
    .{ "+", .add },     .{ "-", .sub },   .{ "*", .mul },     .{ "/", .div },   .{ "%", .rem },
    .{ "band", .band }, .{ "bor", .bor }, .{ "bxor", .bxor }, .{ "shl", .shl }, .{ "shr", .shr },
    .{ "=", .eq },      .{ "<", .lt },    .{ "<=", .le },
});
const prim_types = std.StaticStringMap(TypeId).initComptime(.{
    .{ "void", ty.UNIT }, .{ "bool", ty.BOOL }, .{ "symbol", ty.SYMBOL }, .{ "text", ty.TEXT },     .{ "never", ty.NEVER },
    .{ "any", ty.ANY },   .{ "f32", ty.F32 },   .{ "f64", ty.F64 },       .{ "handle", ty.HANDLE },
});
const Prim = enum { let, type, lambda, @"if", when, cond, case, import, cast, bits, vec, node, get, set, len, copy, spawn, step, view, restore, fail };
const Var = struct { name: []const u8, kind: union(enum) { slot: u16, type_val: TypeId } };
const CompCtx = struct { rt: *elu.Runtime, slab: *emit.Slab, bindings: []const Binding, grants: u64, depth: usize = 0 };

const FnB = struct {
    ctx: *CompCtx,
    parent: ?*FnB = null,
    self_name: []const u8 = "",
    nparams: usize = 0,
    b: emit.Builder,
    vars: std.ArrayList(Var) = .empty,
    caps: std.ArrayList(u16) = .empty,

    fn arena(self: *const FnB) std.mem.Allocator {
        return self.ctx.rt.arena.allocator();
    }
    fn retIfTail(self: *FnB, s: u16, tail: bool) !u16 {
        if (tail and s != NONE) try self.b.emitRet(s);
        return s;
    }
    fn emitRt(self: *FnB, tag: ops.Tag, ret_ty: TypeId, a: u16, x: u16, bv: u64, cv: u64) !u16 {
        const dst = try self.b.allocSlot(ret_ty);
        try self.b.emitRtCall(@intFromPtr(&ops.rtOp), ops.pack(tag, dst, a, x), bv, cv, 1, (tag == .call and cv == 0) or tag == .step);
        return dst;
    }
    fn lookup(self: *FnB, name: []const u8, ret_ty: TypeId) !?Var {
        var i = self.vars.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.vars.items[i].name, name)) return self.vars.items[i];
        }
        if (self.self_name.len > 0 and std.mem.eql(u8, self.self_name, name)) {
            var pfs: [MAX_ARITY]ty.Field = undefined;
            for (0..self.nparams) |pi| pfs[pi] = .{ .ty = self.b.slots.items[pi].ty };
            const sig = try self.ctx.rt.types.intern(.fn_type, pfs[0..self.nparams], ret_ty);
            return .{ .name = name, .kind = .{ .slot = try self.emitRt(.load_self, sig, 0, 0, 0, 0) } };
        }
        if (self.parent) |par| if (try par.lookup(name, ty.UNIT)) |pv| {
            if (pv.kind == .type_val) return pv;
            const psl = par.b.slots.items[pv.kind.slot];
            if (psl.loc == .imm) return .{ .name = name, .kind = .{ .slot = try self.b.allocImm(psl.ty, psl.loc.imm) } };
            const ci: u16 = @intCast(std.mem.indexOfScalar(u16, self.caps.items, pv.kind.slot) orelse blk: {
                if (self.caps.items.len >= MAX_ARITY) return error.ArityMismatch;
                try self.caps.append(self.arena(), pv.kind.slot);
                break :blk self.caps.items.len - 1;
            });
            return .{ .name = name, .kind = .{ .slot = try self.emitRt(.load_cap, psl.ty, ci, 0, 0, 0) } };
        };
        for (self.ctx.bindings) |bind| if (std.mem.eql(u8, bind.name, name)) return .{ .name = name, .kind = .{ .slot = switch (bind.val) {
            .bytes => |bs| try self.emitRt(.bytes, bind.ty, 0, @intCast(bind.ty), @intFromPtr((try self.arena().dupe(u8, bs)).ptr), bs.len),
            .graph => |gs| blk: {
                const u8n = try self.ctx.rt.types.internNode(ty.U8);
                const bs = try self.emitRt(.bytes, u8n, 0, @intCast(u8n), @intFromPtr((try self.arena().dupe(u8, gs)).ptr), gs.len);
                break :blk try self.emitRt(.restore, bind.ty, bs, 0, bind.ty, 0);
            },
            .bits => |v| try self.b.allocImm(bind.ty, v),
        } } };
        return null;
    }
    fn finalize(self: *FnB, ret_ty: TypeId, src: []const u8) !*Fn {
        var pfs: [MAX_ARITY]ty.Field = undefined;
        for (0..self.nparams) |pi| pfs[pi] = .{ .ty = self.b.slots.items[pi].ty };
        const sig = try self.ctx.rt.types.intern(.fn_type, pfs[0..self.nparams], ret_ty);
        const cap_tys = try self.arena().alloc(TypeId, self.caps.items.len);
        if (self.parent) |par| for (self.caps.items, 0..) |cs, i| {
            cap_tys[i] = par.b.slots.items[cs].ty;
        };
        return self.b.finish(self.arena(), self.ctx.slab, sig, cap_tys, src);
    }
};

fn parseType(fb: *FnB, lex: *Lexer) CompileError!TypeId {
    const types = &fb.ctx.rt.types;
    const t = lex.next();
    if (t.kind == .ident) {
        if (t.text.len > 1 and t.text[0] == '?') {
            var il: Lexer = .{ .src = t.text[1..] };
            return types.internOpt(try parseType(fb, &il));
        }
        if (prim_types.get(t.text)) |pt| return pt;
        if (t.text.len >= 2 and (t.text[0] == 'i' or t.text[0] == 'u')) {
            if (std.fmt.parseInt(u8, t.text[1..], 10)) |w| {
                if (w >= 1 and w <= 64) return types.internInt(t.text[0] == 'i', w);
            } else |_| {}
        }
        if (try fb.lookup(t.text, ty.UNIT)) |v| if (v.kind == .type_val) return v.kind.type_val;
        return error.InvalidType;
    }
    if (t.kind != .lbrack) return error.InvalidType;
    const h = try lex.expect(.ident);
    if (std.mem.eql(u8, h.text, "vec")) {
        const elem = try parseType(fb, lex);
        _ = try lex.expect(.rbrack);
        return types.internNode(elem);
    }
    if (std.mem.eql(u8, h.text, "node")) {
        var fs: [MAX_ARITY]ty.Field = undefined;
        var n: usize = 0;
        while (lex.peek().kind != .rbrack) : (n += 1) {
            if (n >= MAX_ARITY) return error.ArityMismatch;
            const nm = if (lex.peek().kind == .sym) lex.next().text else "";
            fs[n] = .{ .name = nm, .ty = try parseType(fb, lex) };
        }
        _ = lex.next();
        return types.intern(.node, fs[0..n], ty.UNIT);
    }
    if (std.mem.eql(u8, h.text, "fn")) {
        var fs: [MAX_ARITY]ty.Field = undefined;
        var n: usize = 0;
        _ = try lex.expect(.lbrack);
        while (lex.peek().kind != .rbrack) : (n += 1) {
            if (n >= MAX_ARITY) return error.ArityMismatch;
            fs[n] = .{ .ty = try parseType(fb, lex) };
        }
        _ = lex.next();
        const ret = try parseType(fb, lex);
        _ = try lex.expect(.rbrack);
        return types.intern(.fn_type, fs[0..n], ret);
    }
    return error.InvalidType;
}

fn readTextLit(alloc: std.mem.Allocator, tok: Tok) CompileError![]const u8 {
    if (tok.kind == .raw) {
        var nq: usize = 0;
        while (nq < tok.text.len and tok.text[nq] == '`') : (nq += 1) {}
        if (nq == 0 or tok.text.len < nq * 2) return error.SyntaxError;
        for (tok.text[tok.text.len - nq ..]) |ch| if (ch != '`') return error.SyntaxError;
        return std.mem.trim(u8, tok.text[nq .. tok.text.len - nq], " \t\r\n");
    }
    if (tok.kind != .str or tok.text.len < 2 or tok.text[0] != '"' or tok.text[tok.text.len - 1] != '"') return error.SyntaxError;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i + 1 < tok.text.len) : (i += 1) {
        if (tok.text[i] == '\\' and i + 2 < tok.text.len) {
            i += 1;
            try out.append(alloc, switch (tok.text[i]) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                '\\' => '\\',
                '"' => '"',
                else => tok.text[i],
            });
        } else try out.append(alloc, tok.text[i]);
    }
    return out.items;
}

fn parseFloat64(s: []const u8) CompileError!f64 {
    if (s.len == 0) return error.SyntaxError;
    var i: usize = 0;
    const neg = s[0] == '-';
    if (neg or s[0] == '+') i += 1;
    var val: f64 = 0;
    var frac: f64 = 0.1;
    var in_frac = false;
    var digits: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '.' and !in_frac) {
            in_frac = true;
        } else if (c >= '0' and c <= '9') {
            digits += 1;
            const d: f64 = @floatFromInt(c - '0');
            if (in_frac) {
                val += d * frac;
                frac *= 0.1;
            } else val = val * 10.0 + d;
        } else if (c == 'e' or c == 'E') {
            i += 1;
            const eneg = i < s.len and s[i] == '-';
            if (eneg or (i < s.len and s[i] == '+')) i += 1;
            const e = std.fmt.parseInt(i32, s[i..], 10) catch return error.SyntaxError;
            val *= std.math.pow(f64, 10.0, @floatFromInt(if (eneg) -e else e));
            break;
        } else return error.SyntaxError;
    }
    if (digits == 0) return error.SyntaxError;
    return if (neg) -val else val;
}

fn parseLitBits(types: *const ty.Table, tok: Tok, target: TypeId) CompileError!u64 {
    const d = types.descs.items[target];
    if (d.kind == .float) {
        const fv = try parseFloat64(tok.text);
        return if (d.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(fv)))) else @bitCast(fv);
    }
    if (d.kind != .int) return error.TypeMismatch;
    return ops.packInt(d, std.fmt.parseInt(i128, tok.text, 0) catch return error.SyntaxError) catch return error.InvalidType;
}

fn compileSeq(fb: *FnB, lex: *Lexer, end: TokKind, expected: ?TypeId, tail: bool, ret_ty: TypeId) CompileError!u16 {
    var last: u16 = NONE;
    var any = false;
    while (lex.peek().kind != end) {
        if (lex.peek().kind == .eof) return error.SyntaxError;
        const saved = lex.pos;
        _ = try lex.captureForm();
        const is_last = lex.peek().kind == end;
        lex.pos = saved;
        last = try compileExpr(fb, lex, if (is_last) expected else null, is_last and tail, ret_ty);
        any = true;
    }
    return if (any) last else error.SyntaxError;
}

fn compileExpr(fb: *FnB, lex: *Lexer, expected: ?TypeId, tail: bool, ret_ty: TypeId) CompileError!u16 {
    const types = &fb.ctx.rt.types;
    const t = lex.next();
    const want_opt = if (expected) |e| types.descs.items[e].kind == .opt else false;
    const inner_exp = if (want_opt) types.descs.items[expected.?].inner else expected;
    const sl: u16 = switch (t.kind) {
        .int => blk: {
            const target = if (inner_exp) |e| (if (types.descs.items[e].kind == .int) e else ty.I64) else ty.I64;
            break :blk try fb.b.allocImm(target, try parseLitBits(types, t, target));
        },
        .flt => blk: {
            const target = if (inner_exp) |e| (if (types.descs.items[e].kind == .float) e else ty.F64) else ty.F64;
            break :blk try fb.b.allocImm(target, try parseLitBits(types, t, target));
        },
        .str, .raw => blk: {
            const bs = try readTextLit(fb.arena(), t);
            break :blk try fb.emitRt(.bytes, ty.TEXT, 0, @intCast(ty.TEXT), @intFromPtr(bs.ptr), bs.len);
        },
        .sym => try fb.b.allocImm(ty.SYMBOL, try fb.ctx.rt.internSymbol(t.text)),
        .ident => blk: {
            if (std.mem.eql(u8, t.text, "nil")) break :blk try fb.b.allocImm(if (want_opt) expected.? else ty.UNIT, 0);
            if (std.mem.eql(u8, t.text, "true") or std.mem.eql(u8, t.text, "false")) break :blk try fb.b.allocImm(ty.BOOL, @intFromBool(t.text[0] == 't'));
            const v = (try fb.lookup(t.text, ret_ty)) orelse return error.UnboundIdentifier;
            break :blk if (v.kind == .slot) v.kind.slot else return error.InvalidForm;
        },
        .lbrack => blk: {
            const ls = try compileList(fb, lex, @intFromPtr(t.text.ptr) - @intFromPtr(lex.src.ptr), expected, if (want_opt) false else tail, "", ret_ty);
            if (!want_opt) return ls;
            break :blk ls;
        },
        else => return error.SyntaxError,
    };
    if (want_opt and sl != NONE and fb.b.slotTy(sl) == inner_exp.?) {
        const wrapped = if (types.isRef(inner_exp.?)) b2: {
            const ns = try fb.b.allocSlot(expected.?);
            try fb.b.emitMov(ns, sl);
            break :b2 ns;
        } else try fb.emitRt(.opt_wrap, expected.?, sl, 0, expected.?, 0);
        return fb.retIfTail(wrapped, tail);
    }
    return fb.retIfTail(sl, tail);
}

fn compileBinOperands(fb: *FnB, lex: *Lexer, exp_a: ?TypeId, ret_ty: TypeId) CompileError!struct { u16, u16 } {
    const a_lit = lex.peek();
    const a = try compileExpr(fb, lex, exp_a, false, ret_ty);
    const b = try compileExpr(fb, lex, if (a_lit.kind == .int or a_lit.kind == .flt) null else fb.b.slotTy(a), false, ret_ty);
    if (fb.b.slotTy(a) != fb.b.slotTy(b) and (a_lit.kind == .int or a_lit.kind == .flt)) {
        const bt = fb.b.slotTy(b);
        fb.b.slots.items[a] = .{ .ty = bt, .loc = .{ .imm = try parseLitBits(&fb.ctx.rt.types, a_lit, bt) } };
    }
    if (fb.b.slotTy(a) != fb.b.slotTy(b)) return error.TypeMismatch;
    return .{ a, b };
}

fn compileArgs(fb: *FnB, lex: *Lexer, exps: []const ?TypeId, ret_ty: TypeId) CompileError![]const u16 {
    const out = try fb.arena().alloc(u16, exps.len);
    for (exps, 0..) |e, i| {
        out[i] = try compileExpr(fb, lex, e, false, ret_ty);
        if (e) |et| if (fb.b.slotTy(out[i]) != et) return error.TypeMismatch;
    }
    return out;
}

fn compileList(fb: *FnB, lex: *Lexer, form_start: usize, expected: ?TypeId, tail: bool, bind_name: []const u8, ret_ty: TypeId) CompileError!u16 {
    const types = &fb.ctx.rt.types;
    if (fb.ctx.depth >= MAX_COMPILE_DEPTH) return error.SyntaxError;
    fb.ctx.depth += 1;
    defer fb.ctx.depth -= 1;

    if (lex.peek().kind == .ident) {
        const name = lex.peek().text;
        if (bin_ops.get(name)) |op| {
            _ = lex.next();
            const is_cmp = @backingInt(op) >= @backingInt(emit.Op.eq);
            const ab = try compileBinOperands(fb, lex, if (!is_cmp) expected else null, ret_ty);
            if (!is_cmp and lex.peek().kind != .rbrack) {
                const dt = fb.b.slotTy(ab[0]);
                if (!types.isVec(dt)) return error.TypeMismatch;
                const c = try compileExpr(fb, lex, dt, false, ret_ty);
                if (fb.b.slotTy(c) != dt) return error.TypeMismatch;
                _ = try lex.expect(.rbrack);
                return fb.retIfTail(try fb.emitRt(.vector, dt, ab[0], ab[1], c, @backingInt(op)), tail);
            }
            _ = try lex.expect(.rbrack);
            const at = fb.b.slotTy(ab[0]);
            if (!is_cmp and !types.isNumeric(at)) return error.TypeMismatch;
            const fast = emit.isFastScalar(types, at) or (op == .eq and types.descs.items[at].kind == .opt);
            if (is_cmp and fast) return fb.retIfTail(try fb.b.emitCmp(op, ab[0], ab[1]), tail);
            if (fast and (@backingInt(op) <= @backingInt(emit.Op.bxor) and (op != .div or at == ty.F64))) return fb.retIfTail(try fb.b.emitBin(op, at, ab[0], ab[1]), tail);
            return fb.retIfTail(try fb.emitRt(.bin, if (is_cmp) ty.BOOL else at, ab[0], ab[1], @backingInt(op), 0), tail);
        }
        if (std.meta.stringToEnum(Prim, name)) |p| {
            _ = lex.next();
            const res: u16 = switch (p) {
                .lambda => return compileLambda(fb, lex, form_start, tail, bind_name),
                .@"if" => return compileIf(fb, lex, expected, tail, ret_ty),
                .when => return compileWhen(fb, lex, expected, tail, ret_ty),
                .cond => return compileMultiBranch(fb, lex, expected, tail, ret_ty, false),
                .case => return compileMultiBranch(fb, lex, expected, tail, ret_ty, true),
                .let => blk: {
                    const nm = (try lex.expect(.ident)).text;
                    const sl = if (lex.peek().kind == .lbrack) b2: {
                        const lb = lex.next();
                        break :b2 try compileList(fb, lex, @intFromPtr(lb.text.ptr) - @intFromPtr(lex.src.ptr), null, false, nm, ret_ty);
                    } else try compileExpr(fb, lex, null, false, ret_ty);
                    try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .slot = sl } });
                    break :blk if (tail) try fb.b.allocImm(ty.UNIT, 0) else NONE;
                },
                .type => blk: {
                    const nm = (try lex.expect(.ident)).text;
                    try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .type_val = try parseType(fb, lex) } });
                    break :blk if (tail) try fb.b.allocImm(ty.UNIT, 0) else NONE;
                },
                .import => blk: {
                    const sp = (try lex.expect(.sym)).text;
                    const nm = if (std.mem.eql(u8, sp, "file")) try readTextLit(fb.arena(), lex.next()) else (try lex.expect(.sym)).text;
                    if (std.mem.eql(u8, sp, "host")) {
                        const hb = try fb.ctx.rt.resolveHost(nm, fb.ctx.grants);
                        break :blk try fb.b.allocImm(hb.ty, hb.val.bits);
                    }
                    const r = fb.ctx.rt.src_resolver orelse return error.UnboundIdentifier;
                    const msrc = r(fb.ctx.rt.src_ctx.?, sp, nm) orelse return error.UnboundIdentifier;
                    const sv = fb.vars.items.len;
                    defer fb.vars.items.len = sv;
                    var ml: Lexer = .{ .src = msrc };
                    break :blk try compileSeq(fb, &ml, .eof, expected, false, ret_ty);
                },
                .cast, .bits => blk: {
                    const v = try compileExpr(fb, lex, null, false, ret_ty);
                    const dt = try parseType(fb, lex);
                    const st = fb.b.slotTy(v);
                    if (p == .bits and (!types.isNumeric(st) or !types.isNumeric(dt) or types.bitWidth(st) != types.bitWidth(dt))) return error.TypeMismatch;
                    break :blk try fb.emitRt(.cast, dt, v, @intFromBool(p == .bits), dt, 0);
                },
                .vec => blk: {
                    const n = try compileExpr(fb, lex, ty.U64, false, ret_ty);
                    const init_src = try lex.captureForm();
                    const elem = try parseType(fb, lex);
                    var il: Lexer = .{ .src = init_src };
                    const iv = try compileExpr(fb, &il, elem, false, ret_ty);
                    if (fb.b.slotTy(iv) != elem) return error.TypeMismatch;
                    const dt = try types.internNode(elem);
                    break :blk try fb.emitRt(.node_dyn, dt, n, iv, dt, 0);
                },
                .node => blk: {
                    const named = lex.peek().kind == .sym;
                    const exp_node = if (expected) |e| (if (types.descs.items[e].kind == .node and types.descs.items[e].fields.len > 0) e else null) else null;
                    var fs: [MAX_ARITY]ty.Field = undefined;
                    var vals: [MAX_ARITY]u16 = undefined;
                    var n: usize = 0;
                    while (lex.peek().kind != .rbrack) : (n += 1) {
                        if (n >= MAX_ARITY) return error.ArityMismatch;
                        const nm = if (named) (try lex.expect(.sym)).text else "";
                        const idx = if (named and exp_node != null) (types.fieldIndex(exp_node.?, nm) orelse return error.TypeMismatch) else n;
                        const ef: ?TypeId = if (exp_node) |en| (if (idx < types.descs.items[en].fields.len) types.descs.items[en].fields[idx].ty else null) else null;
                        vals[idx] = try compileExpr(fb, lex, ef, false, ret_ty);
                        fs[n] = .{ .name = nm, .ty = fb.b.slotTy(vals[idx]) };
                    }
                    const rty = if (exp_node != null and n == types.descs.items[exp_node.?].fields.len) exp_node.? else try types.intern(.node, fs[0..n], ty.UNIT);
                    const vp = if (n > 0) @intFromPtr((try fb.arena().dupe(u16, vals[0..n])).ptr) else 0;
                    break :blk try fb.emitRt(.node_fix, rty, 0, @intCast(n), rty, vp);
                },
                .get, .set => blk: {
                    const obj = try compileExpr(fb, lex, null, false, ret_ty);
                    const ot = fb.b.slotTy(obj);
                    const od = types.descs.items[ot];
                    if (ot == ty.TEXT or (od.kind == .node and od.fields.len == 0)) {
                        const et = if (ot == ty.TEXT) ty.U8 else od.inner;
                        const idx = try compileExpr(fb, lex, ty.U64, false, ret_ty);
                        break :blk if (p == .get) try fb.emitRt(.get, et, obj, idx, 0, 0) else try fb.emitRt(.set, ot, obj, try compileExpr(fb, lex, et, false, ret_ty), idx, 0);
                    }
                    if (od.kind != .node) return error.TypeMismatch;
                    const kt = lex.next();
                    const fi = if (kt.kind == .sym) (types.fieldIndex(ot, kt.text) orelse return error.InvalidForm) else if (kt.kind == .int) (std.fmt.parseInt(usize, kt.text, 10) catch return error.InvalidForm) else return error.InvalidForm;
                    if (fi >= od.fields.len) return error.InvalidForm;
                    const ft = od.fields[fi].ty;
                    break :blk if (p == .get) try fb.b.emitFieldGet(obj, @intCast(fi), ft) else try fb.b.emitFieldSet(obj, @intCast(fi), try compileExpr(fb, lex, ft, false, ret_ty));
                },
                .len => blk: {
                    const obj = try compileExpr(fb, lex, null, false, ret_ty);
                    const ot = fb.b.slotTy(obj);
                    if (ot != ty.TEXT and !types.isVec(ot)) return error.TypeMismatch;
                    break :blk try fb.b.emitLen(obj);
                },
                .view => blk: {
                    const a = try compileExpr(fb, lex, null, false, ret_ty);
                    const dt = try types.internNode(ty.U8);
                    break :blk try fb.emitRt(.view, dt, a, 0, fb.b.slotTy(a), dt);
                },
                .restore => blk: {
                    const u8n = try types.internNode(ty.U8);
                    const a = try compileExpr(fb, lex, u8n, false, ret_ty);
                    if (fb.b.slotTy(a) != u8n) return error.TypeMismatch;
                    const dt = if (lex.peek().kind != .rbrack) try parseType(fb, lex) else (expected orelse ty.ANY);
                    break :blk try fb.emitRt(.restore, dt, a, 0, dt, 0);
                },
                .copy => blk: {
                    const d = try compileExpr(fb, lex, null, false, ret_ty);
                    const dt = fb.b.slotTy(d);
                    if (!types.isVec(dt)) return error.TypeMismatch;
                    const rest = try compileArgs(fb, lex, &.{ ty.U64, dt, ty.U64, ty.U64 }, ret_ty);
                    const av = try fb.arena().dupe(u16, &.{ d, rest[0], rest[1], rest[2], rest[3] });
                    break :blk try fb.emitRt(.copy, dt, 0, 0, @intFromPtr(av.ptr), 0);
                },
                .spawn => blk: {
                    const av = try compileArgs(fb, lex, &.{ ty.TEXT, null, ty.U64, ty.U64 }, ret_ty);
                    const et = fb.b.slotTy(av[1]);
                    if (et != ty.UNIT and (types.descs.items[et].kind != .node or types.descs.items[et].fields.len == 0)) return error.TypeMismatch;
                    break :blk try fb.emitRt(.spawn, ty.HANDLE, 0, 0, @intFromPtr(av.ptr), 0);
                },
                .step => blk: {
                    const ch = try compileExpr(fb, lex, ty.HANDLE, false, ret_ty);
                    const q = try compileExpr(fb, lex, ty.U64, false, ret_ty);
                    const rty = try types.intern(.node, &.{ .{ .name = "status", .ty = ty.SYMBOL }, .{ .name = "val", .ty = ty.ANY } }, ty.UNIT);
                    break :blk try fb.emitRt(.step, rty, ch, q, rty, 0);
                },
                .fail => {
                    const reason: u64 = if (lex.peek().kind != .rbrack) try compileExpr(fb, lex, ty.SYMBOL, false, ret_ty) else NONE;
                    _ = try lex.expect(.rbrack);
                    try fb.b.emitRtCall(@intFromPtr(&ops.rtOp), ops.pack(.fail, 0, @truncate(reason), 0), 0, 0, 1, false);
                    return NONE;
                },
            };
            _ = try lex.expect(.rbrack);
            return fb.retIfTail(res, tail);
        }
        if (tail and fb.self_name.len > 0 and std.mem.eql(u8, name, fb.self_name)) {
            _ = lex.next();
            var args: [MAX_ARITY]u16 = undefined;
            var na: usize = 0;
            while (lex.peek().kind != .rbrack) : (na += 1) {
                if (na >= fb.nparams) return error.ArityMismatch;
                args[na] = try compileExpr(fb, lex, fb.b.slots.items[na].ty, false, ret_ty);
                if (fb.b.slotTy(args[na]) != fb.b.slots.items[na].ty) return error.TypeMismatch;
            }
            _ = lex.next();
            if (na != fb.nparams) return error.ArityMismatch;
            try fb.b.emitTailSelf(args[0..na]);
            return NONE;
        }
    }

    const callee = try compileExpr(fb, lex, null, false, ret_ty);
    const cd = types.descs.items[fb.b.slotTy(callee)];
    if (cd.kind != .fn_type) return error.TypeMismatch;
    var args: [MAX_ARITY]u16 = undefined;
    var na: usize = 0;
    while (lex.peek().kind != .rbrack) : (na += 1) {
        if (na >= cd.fields.len) return error.ArityMismatch;
        args[na] = try compileExpr(fb, lex, cd.fields[na].ty, false, ret_ty);
        if (fb.b.slotTy(args[na]) != cd.fields[na].ty) return error.TypeMismatch;
    }
    _ = lex.next();
    if (na != cd.fields.len) return error.ArityMismatch;
    const ap = if (na > 0) @intFromPtr((try fb.arena().dupe(u16, args[0..na])).ptr) else 0;
    return fb.retIfTail(try fb.emitRt(.call, cd.inner, callee, @intCast(na), ap, @intFromBool(tail)), tail);
}

fn compileLambda(fb: *FnB, lex: *Lexer, form_start: usize, tail: bool, sname: []const u8) CompileError!u16 {
    _ = try lex.expect(.lbrack);
    var child: FnB = .{ .ctx = fb.ctx, .parent = fb, .self_name = sname, .b = emit.Builder.init(fb.ctx.rt.gpa, &fb.ctx.rt.types) };
    defer child.b.deinit();
    while (lex.peek().kind != .rbrack) {
        if (child.nparams >= MAX_ARITY) return error.ArityMismatch;
        const pn = (try lex.expect(.ident)).text;
        try child.vars.append(child.arena(), .{ .name = pn, .kind = .{ .slot = try child.b.allocSlot(try parseType(&child, lex)) } });
        child.nparams += 1;
    }
    _ = lex.next();
    var forms: std.ArrayList([]const u8) = .empty;
    while (lex.peek().kind != .rbrack) try forms.append(fb.arena(), try lex.captureForm());
    _ = lex.next();
    if (forms.items.len < 2) return error.SyntaxError;
    var tl: Lexer = .{ .src = forms.items[forms.items.len - 1] };
    const ret_ty = try parseType(&child, &tl);
    try child.b.begin(child.nparams);
    for (forms.items[0 .. forms.items.len - 1], 0..) |fsrc, i| {
        var fl: Lexer = .{ .src = fsrc };
        const is_last = i + 1 == forms.items.len - 1;
        _ = try compileExpr(&child, &fl, if (is_last) ret_ty else null, is_last, ret_ty);
    }
    const f = try child.finalize(ret_ty, lex.src[form_start..lex.pos]);
    const cp = if (child.caps.items.len > 0) @intFromPtr((try fb.arena().dupe(u16, child.caps.items)).ptr) else 0;
    return fb.retIfTail(try fb.emitRt(.closure, f.sig, 0, @intCast(child.caps.items.len), @intFromPtr(f), cp), tail);
}

// --- Unified streaming branch compiler (if / when / cond / case) ---

const OptBind = struct { name: []const u8, opt: u16, inner: TypeId };
const CondJump = struct { br_off: usize, bind: ?OptBind = null };

fn compileCond(fb: *FnB, lex: *Lexer, ret_ty: TypeId) CompileError!CondJump {
    const saved = lex.pos;
    if (lex.peek().kind == .lbrack) {
        _ = lex.next();
        const pk = lex.peek();
        if (pk.kind == .ident and std.mem.eql(u8, pk.text, "let")) {
            _ = lex.next();
            const nm = (try lex.expect(.ident)).text;
            const opt = try compileExpr(fb, lex, null, false, ret_ty);
            _ = try lex.expect(.rbrack);
            const od = fb.ctx.rt.types.descs.items[fb.b.slotTy(opt)];
            if (od.kind != .opt) return error.TypeMismatch;
            return .{ .br_off = try fb.b.emitBrFalse(opt), .bind = .{ .name = nm, .opt = opt, .inner = od.inner } };
        }
        if (pk.kind == .ident) if (bin_ops.get(pk.text)) |op| if (@backingInt(op) >= @backingInt(emit.Op.eq)) {
            _ = lex.next();
            const ab = try compileBinOperands(fb, lex, null, ret_ty);
            _ = try lex.expect(.rbrack);
            const at = fb.b.slotTy(ab[0]);
            if (emit.isFastScalar(&fb.ctx.rt.types, at) or (op == .eq and fb.ctx.rt.types.descs.items[at].kind == .opt)) {
                const cc = try fb.b.emitCmpCond(op, ab[0], ab[1]);
                fb.b.span_cost += 1;
                return .{ .br_off = try fb.b.em.jcc(cc.invert()) };
            }
            return .{ .br_off = try fb.b.emitBrFalse(try fb.emitRt(.bin, ty.BOOL, ab[0], ab[1], @backingInt(op), 0)) };
        };
        lex.pos = saved;
    }
    const cs = try compileExpr(fb, lex, ty.BOOL, false, ret_ty);
    if (fb.b.slotTy(cs) != ty.BOOL) return error.TypeMismatch;
    return .{ .br_off = try fb.b.emitBrFalse(cs) };
}

const Branch = struct {
    res_ty: ?TypeId,
    out: u16 = NONE,
    jumps: [32]usize = undefined,
    nj: usize = 0,
    tail: bool,
    total: bool,

    fn merge(self: *Branch, fb: *FnB, ts: u16, is_last: bool) CompileError!void {
        if (!self.total) {
            if (self.tail and ts != NONE and fb.b.slotTy(ts) != ty.UNIT and fb.b.slotTy(ts) != ty.NEVER) return error.TypeMismatch;
            return;
        }
        const tt = fb.b.slotTy(ts);
        if (self.res_ty == null or self.res_ty.? == ty.NEVER) self.res_ty = tt else if (tt != ty.NEVER and tt != self.res_ty.?) return error.TypeMismatch;
        if (!self.tail and ts != NONE) {
            if (self.out == NONE) {
                if (!is_last and fb.b.slots.items[ts].loc == .imm) {
                    self.out = try fb.b.allocSlot(tt);
                    try fb.b.emitMov(self.out, ts);
                } else self.out = ts;
            } else try fb.b.emitMov(self.out, ts);
        }
    }
    fn endArm(self: *Branch, fb: *FnB, br_off: usize, post_cmp: u32) CompileError!void {
        if (!self.tail) {
            if (self.nj >= self.jumps.len) return error.InvalidForm;
            self.jumps[self.nj] = try fb.b.em.jmp();
            self.nj += 1;
        }
        fb.b.em.patch(br_off, fb.b.em.pos());
        fb.b.span_cost = post_cmp;
    }
    fn finish(self: *Branch, fb: *FnB) CompileError!u16 {
        if (!self.total) {
            const nil_s = try fb.b.allocImm(ty.UNIT, 0);
            if (self.tail) try fb.b.emitRet(nil_s) else self.out = nil_s;
        }
        for (self.jumps[0..self.nj]) |jp| fb.b.em.patch(jp, fb.b.em.pos());
        return self.out;
    }
};

fn bindOpt(fb: *FnB, ob: ?OptBind) CompileError!void {
    const b = ob orelse return;
    const val_s = try fb.b.allocSlot(b.inner);
    try fb.b.emitMov(val_s, if (fb.ctx.rt.types.isRef(b.inner)) b.opt else try fb.b.emitFieldGet(b.opt, 0, b.inner));
    try fb.vars.append(fb.arena(), .{ .name = b.name, .kind = .{ .slot = val_s } });
}

fn compileIf(fb: *FnB, lex: *Lexer, expected: ?TypeId, tail: bool, ret_ty: TypeId) CompileError!u16 {
    const cj = try compileCond(fb, lex, ret_ty);
    const post_cmp = fb.b.span_cost;
    var br: Branch = .{ .res_ty = expected, .tail = tail, .total = true };
    {
        const sv = fb.vars.items.len;
        defer fb.vars.items.len = sv;
        try bindOpt(fb, cj.bind);
        try br.merge(fb, try compileExpr(fb, lex, br.res_ty, tail, ret_ty), false);
    }
    try br.endArm(fb, cj.br_off, post_cmp);
    try br.merge(fb, try compileExpr(fb, lex, br.res_ty, tail, ret_ty), true);
    _ = try lex.expect(.rbrack);
    return br.finish(fb);
}

fn compileWhen(fb: *FnB, lex: *Lexer, expected: ?TypeId, tail: bool, ret_ty: TypeId) CompileError!u16 {
    if (expected != null and expected.? != ty.UNIT and expected.? != ty.NEVER) return error.TypeMismatch;
    const cj = try compileCond(fb, lex, ret_ty);
    const post_cmp = fb.b.span_cost;
    var br: Branch = .{ .res_ty = ty.UNIT, .tail = tail, .total = false };
    {
        const sv = fb.vars.items.len;
        defer fb.vars.items.len = sv;
        try bindOpt(fb, cj.bind);
        try br.merge(fb, try compileSeq(fb, lex, .rbrack, if (tail) ty.UNIT else null, tail, ret_ty), false);
    }
    _ = try lex.expect(.rbrack);
    try br.endArm(fb, cj.br_off, post_cmp);
    return br.finish(fb);
}

fn compileMultiBranch(fb: *FnB, lex: *Lexer, expected: ?TypeId, tail: bool, ret_ty: TypeId, comptime is_case: bool) CompileError!u16 {
    const types = &fb.ctx.rt.types;
    const sv_slot: u16 = if (is_case) try compileExpr(fb, lex, null, false, ret_ty) else NONE;
    const st: TypeId = if (is_case) fb.b.slotTy(sv_slot) else ty.UNIT;
    const sd = types.descs.items[st];
    if (is_case and sd.kind != .int and sd.kind != .bool and sd.kind != .symbol and sd.kind != .text) return error.TypeMismatch;

    var br: Branch = .{ .res_ty = expected, .tail = tail, .total = false };
    var seen_bits: [32]u64 = undefined;
    var seen_strs: [32][]const u8 = undefined;
    var nseen: usize = 0;
    var n: usize = 0;

    while (lex.peek().kind != .rbrack) : (n += 1) {
        _ = try lex.expect(.lbrack);
        const is_else = lex.peek().kind == .ident and std.mem.eql(u8, lex.peek().text, "else");
        if (is_else) {
            _ = lex.next();
            br.total = true;
            const sv = fb.vars.items.len;
            defer fb.vars.items.len = sv;
            try br.merge(fb, try compileSeq(fb, lex, .rbrack, br.res_ty, tail, ret_ty), true);
            _ = try lex.expect(.rbrack);
            if (lex.peek().kind != .rbrack) return error.SyntaxError;
            break;
        }
        var cj: CondJump = .{ .br_off = 0 };
        var is_last_bool = false;
        if (!is_case) {
            cj = try compileCond(fb, lex, ret_ty);
        } else {
            const kt = lex.next();
            const ks: u16 = if (sd.kind == .text) blk: {
                const bs = try readTextLit(fb.arena(), kt);
                for (seen_strs[0..nseen]) |prev| if (std.mem.eql(u8, prev, bs)) return error.InvalidForm;
                if (nseen >= seen_strs.len) return error.InvalidForm;
                seen_strs[nseen] = bs;
                nseen += 1;
                break :blk try fb.emitRt(.bytes, ty.TEXT, 0, @intCast(ty.TEXT), @intFromPtr(bs.ptr), bs.len);
            } else blk: {
                const kb: u64 = switch (sd.kind) {
                    .int => if (kt.kind == .int) try parseLitBits(types, kt, st) else return error.TypeMismatch,
                    .bool => if (kt.kind == .ident and std.mem.eql(u8, kt.text, "true")) 1 else if (kt.kind == .ident and std.mem.eql(u8, kt.text, "false")) 0 else return error.TypeMismatch,
                    .symbol => if (kt.kind == .sym) try fb.ctx.rt.internSymbol(kt.text) else return error.TypeMismatch,
                    else => unreachable,
                };
                for (seen_bits[0..nseen]) |prev| if (prev == kb) return error.InvalidForm;
                if (nseen >= seen_bits.len) return error.InvalidForm;
                seen_bits[nseen] = kb;
                nseen += 1;
                break :blk try fb.b.allocImm(st, kb);
            };
            is_last_bool = sd.kind == .bool and nseen == 2;
            if (!is_last_bool) {
                if (emit.isFastScalar(types, st)) {
                    const cc = try fb.b.emitCmpCond(.eq, sv_slot, ks);
                    fb.b.span_cost += 1;
                    cj.br_off = try fb.b.em.jcc(cc.invert());
                } else {
                    cj.br_off = try fb.b.emitBrFalse(try fb.emitRt(.bin, ty.BOOL, sv_slot, ks, @backingInt(emit.Op.eq), 0));
                }
            } else br.total = true;
        }
        const post_cmp = fb.b.span_cost;
        const sv = fb.vars.items.len;
        defer fb.vars.items.len = sv;
        try bindOpt(fb, cj.bind);
        const prev_total = br.total;
        br.total = true;
        try br.merge(fb, try compileSeq(fb, lex, .rbrack, br.res_ty, tail, ret_ty), is_last_bool);
        br.total = prev_total;
        _ = try lex.expect(.rbrack);
        if (!is_last_bool) try br.endArm(fb, cj.br_off, post_cmp);
    }
    _ = try lex.expect(.rbrack);
    if (n == 0) return error.SyntaxError;
    if (!br.total and expected != null and expected.? != ty.UNIT and expected.? != ty.NEVER) return error.TypeMismatch;
    return br.finish(fb);
}

pub fn compileWithGrants(rt: *elu.Runtime, src: []const u8, expected: ?TypeId, bindings: []const Binding, allowed_grants: u64) CompileError!*Fn {
    var lex: Lexer = .{ .src = src };
    errdefer {
        const lc = lex.lineCol();
        rt.err_line = lc[0];
        rt.err_col = lc[1];
    }
    var slab: emit.Slab = .{ .gpa = rt.gpa };
    defer slab.deinit();
    var ctx: CompCtx = .{ .rt = rt, .slab = &slab, .bindings = bindings, .grants = allowed_grants };
    var fb: FnB = .{ .ctx = &ctx, .b = emit.Builder.init(rt.gpa, &rt.types) };
    defer fb.b.deinit();
    try fb.b.begin(0);
    const last = try compileSeq(&fb, &lex, .eof, expected, true, expected orelse ty.UNIT);
    const f = try fb.finalize(expected orelse fb.b.slotTy(last), src);
    try slab.commit(&rt.pool, rt.arena.allocator());
    return f;
}
