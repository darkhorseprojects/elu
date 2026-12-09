const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const emit = @import("emit.zig");
const ops = @import("ops.zig");
const graph = @import("graph.zig");

const TypeId = ty.TypeId;
const Fn = emit.Fn;
const NONE = emit.NONE;
const MAX_ARITY = emit.MAX_ARITY;
const MAX_COMPILE_DEPTH: usize = 128;

pub const CompileError = error{ SyntaxError, UnboundIdentifier, TypeMismatch, ArityMismatch, InvalidForm, InvalidType, AuthorityDenied, InvalidUtf8, OutOfMemory };
pub const Binding = struct { name: []const u8, ty: TypeId, val: union(enum) { bits: u64, bytes: []const u8 } = .{ .bits = 0 } };
pub const Env = union(enum) { none, graph: []const u8, live: TypeId };

const Res = struct { s: u16, t: TypeId };
const TokKind = enum { lbrack, rbrack, ident, sym, str, raw, int, flt, eof };
const Tok = struct { kind: TokKind, text: []const u8 };

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    tok_start: usize = 0,
    tok_len: u16 = 1,
    fn peek(self: *Lexer) Tok {
        const p = self.pos;
        const ts = self.tok_start;
        const tl = self.tok_len;
        defer {
            self.pos = p;
            self.tok_start = ts;
            self.tok_len = tl;
        }
        return self.next();
    }
    fn expect(self: *Lexer, k: TokKind) CompileError!Tok {
        const t = self.next();
        return if (t.kind == k) t else error.SyntaxError;
    }
    fn tokOff(self: *const Lexer, t: Tok) usize {
        return @intFromPtr(t.text.ptr) - @intFromPtr(self.src.ptr);
    }
    fn lineAt(self: *const Lexer, off: usize) u32 {
        return @intCast(std.mem.count(u8, self.src[0..@min(off, self.src.len)], "\n") + 1);
    }
    fn captureErr(self: *const Lexer, rt: *elu.Runtime, origin: []const u8) void {
        const off = @min(self.tok_start, self.src.len);
        const pre = self.src[0..off];
        const line: u32 = @intCast(std.mem.count(u8, pre, "\n") + 1);
        const line_start: usize = if (std.mem.lastIndexOfScalar(u8, pre, '\n')) |nl| nl + 1 else 0;
        const line_end: usize = std.mem.indexOfScalarPos(u8, self.src, line_start, '\n') orelse self.src.len;
        const col: u32 = @intCast(off - line_start + 1);
        const max_span: usize = @max(@as(usize, 1), line_end -| off);
        rt.setErrLoc(origin, line, col, @intCast(@min(@as(usize, self.tok_len), max_span)), self.src[line_start..line_end]);
    }
    fn captureForm(self: *Lexer) CompileError![]const u8 {
        const f = self.next();
        if (f.kind == .eof or f.kind == .rbrack) return error.SyntaxError;
        if (f.kind != .lbrack) return if (f.kind == .sym) self.src[self.tokOff(f) - 1 .. self.pos] else f.text;
        const start = self.tokOff(f);
        var depth: usize = 1;
        while (depth > 0) {
            const t = self.next();
            if (t.kind == .eof) return error.SyntaxError;
            if (t.kind == .lbrack) {
                depth += 1;
                if (depth > MAX_COMPILE_DEPTH) return error.SyntaxError;
            } else if (t.kind == .rbrack) depth -= 1;
        }
        return self.src[start..self.pos];
    }
    fn next(self: *Lexer) Tok {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') self.pos += 1 else if (c == '#') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            } else break;
        }
        if (self.pos >= self.src.len) {
            self.tok_start = self.src.len;
            self.tok_len = 1;
            return .{ .kind = .eof, .text = "" };
        }
        const s = self.pos;
        self.tok_start = s;
        const c = self.src[self.pos];
        if (c == '[' or c == ']') {
            self.pos += 1;
            self.tok_len = 1;
            return .{ .kind = if (c == '[') .lbrack else .rbrack, .text = self.src[s..self.pos] };
        }
        if (c == '"') {
            self.pos += 1;
            while (self.pos < self.src.len and self.src[self.pos] != '"') : (self.pos += 1) if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 1;
            };
            if (self.pos < self.src.len) self.pos += 1;
            self.tok_len = @intCast(@min(self.pos - s, 160));
            return .{ .kind = .str, .text = self.src[s..self.pos] };
        }
        if (c == '`') {
            var nq: usize = 0;
            while (self.pos < self.src.len and self.src[self.pos] == '`') : (nq += 1) self.pos += 1;
            var run: usize = 0;
            while (self.pos < self.src.len) : (self.pos += 1) {
                run = if (self.src[self.pos] == '`') run + 1 else 0;
                if (run == nq) {
                    self.pos += 1;
                    break;
                }
            }
            self.tok_len = @intCast(@min(self.pos - s, 160));
            return .{ .kind = .raw, .text = self.src[s..self.pos] };
        }
        while (self.pos < self.src.len and std.mem.indexOfScalar(u8, " \t\r\n[]#\"`", self.src[self.pos]) == null) self.pos += 1;
        const txt = self.src[s..self.pos];
        self.tok_len = @intCast(@min(txt.len, 160));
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
const CompCtx = struct { rt: *elu.Runtime, alloc: std.mem.Allocator, stage: *emit.Stage, bindings: []const Binding, grants: u64, origin: []const u8 = "<main>", pinned_imports: ?[]const emit.Import = null, imports: std.ArrayList(emit.Import) = .empty, depth: usize = 0 };

const FnB = struct {
    ctx: *CompCtx,
    parent: ?*FnB = null,
    self_name: []const u8 = "",
    src_line: u32 = 1,
    nparams: usize = 0,
    ret_ty: TypeId = ty.UNIT,
    b: emit.Builder,
    vars: std.ArrayList(Var) = .empty,
    caps: std.ArrayList(u16) = .empty,

    fn arena(self: *const FnB) std.mem.Allocator {
        return self.ctx.stage.unit.arena.allocator();
    }
    fn val(self: *FnB, lex: *Lexer, expected: ?TypeId) CompileError!u16 {
        const r = try compileExpr(self, lex, expected, false);
        return if (r.s == NONE) error.InvalidForm else r.s;
    }
    fn selfSig(self: *FnB, rty: TypeId) !TypeId {
        var pfs: [MAX_ARITY]ty.Field = undefined;
        for (0..self.nparams) |pi| pfs[pi] = .{ .ty = self.b.slots.items[pi].ty };
        return self.ctx.rt.types.intern(.fn_type, pfs[0..self.nparams], rty);
    }
    fn emitRt(self: *FnB, tag: ops.Tag, rty: TypeId, a: u16, x: u16, bv: u64, cv: u64) !u16 {
        const dst = try self.b.allocSlot(rty);
        const resumable = (tag == .call and cv == 0) or tag == .step;
        try self.b.emitRtCall(@intFromPtr(&ops.rtOp), ops.pack(tag, dst, a, x), bv, cv, 1, resumable, if (resumable) dst else std.math.maxInt(u32));
        self.b.markLive(dst);
        return dst;
    }
    fn emitBytes(self: *FnB, dt: TypeId, bs: []const u8) !u16 {
        return self.emitRt(.bytes, dt, 0, @intCast(dt), @intFromPtr(bs.ptr), bs.len);
    }
    fn lookup(self: *FnB, name: []const u8) !?Var {
        var i = self.vars.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.vars.items[i].name, name)) return self.vars.items[i];
        }
        if (self.self_name.len > 0 and std.mem.eql(u8, self.self_name, name)) return .{ .name = name, .kind = .{ .slot = try self.emitRt(.load_self, try self.selfSig(self.ret_ty), 0, 0, 0, 0) } };
        if (self.parent) |par| if (try par.lookup(name)) |pv| {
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
            .bytes => |bs| try self.emitBytes(bind.ty, try self.arena().dupe(u8, bs)),
            .bits => |v| try self.b.allocImm(bind.ty, v),
        } } };
        return null;
    }
    fn finalize(self: *FnB, rty: TypeId, src: []const u8) !*Fn {
        const cap_tys = try self.arena().alloc(TypeId, self.caps.items.len);
        if (self.parent) |par| for (self.caps.items, 0..) |cs, i| {
            cap_tys[i] = par.b.slots.items[cs].ty;
        };
        const fn_name = if (self.self_name.len > 0) self.self_name else if (self.parent == null) "<entry>" else "<lambda>";
        return self.b.finish(self.ctx.stage, try self.selfSig(rty), cap_tys, src, self.ctx.origin, fn_name, self.src_line);
    }
};

fn parseType(fb: *FnB, lex: *Lexer) CompileError!TypeId {
    if (fb.ctx.depth >= MAX_COMPILE_DEPTH) return error.SyntaxError;
    fb.ctx.depth += 1;
    defer fb.ctx.depth -= 1;
    const types = &fb.ctx.rt.types;
    const t = lex.next();
    if (t.kind == .ident) {
        if (t.text.len > 1 and t.text[0] == '?') {
            var il: Lexer = .{ .src = t.text[1..] };
            const inner = try parseType(fb, &il);
            return if (il.peek().kind == .eof) types.internOpt(inner) else error.InvalidType;
        }
        if (prim_types.get(t.text)) |pt| return pt;
        if (t.text.len >= 2 and (t.text[0] == 'i' or t.text[0] == 'u')) {
            if (std.fmt.parseInt(u8, t.text[1..], 10)) |w| if (w >= 1 and w <= 64) return types.internInt(t.text[0] == 'i', w) else {} else |_| {}
        }
        if (try fb.lookup(t.text)) |v| if (v.kind == .type_val) return v.kind.type_val;
        fb.ctx.rt.setErr("unknown type '{s}'", .{t.text});
        return error.InvalidType;
    }
    if (t.kind != .lbrack) return error.InvalidType;
    const h = try lex.expect(.ident);
    if (std.mem.eql(u8, h.text, "vec")) {
        const elem = try parseType(fb, lex);
        _ = try lex.expect(.rbrack);
        return types.internNode(elem);
    }
    var fs: [MAX_ARITY]ty.Field = undefined;
    var n: usize = 0;
    if (std.mem.eql(u8, h.text, "node")) {
        while (lex.peek().kind != .rbrack) : (n += 1) {
            if (n >= MAX_ARITY) return error.ArityMismatch;
            const nm = if (lex.peek().kind == .sym) lex.next().text else "";
            if (nm.len > 0) for (fs[0..n]) |prev| if (std.mem.eql(u8, prev.name, nm)) return error.InvalidType;
            fs[n] = .{ .name = nm, .ty = try parseType(fb, lex) };
        }
        _ = lex.next();
        return types.intern(.node, fs[0..n], ty.UNIT);
    }
    if (std.mem.eql(u8, h.text, "fn")) {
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
        const inner = std.mem.trim(u8, tok.text[nq .. tok.text.len - nq], " \t\r\n");
        if (!std.unicode.utf8ValidateSlice(inner)) return error.InvalidUtf8;
        return try alloc.dupe(u8, inner);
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
    if (!std.unicode.utf8ValidateSlice(out.items)) return error.InvalidUtf8;
    return out.items;
}

fn parseLitBits(types: *const ty.Table, tok: Tok, target: TypeId) CompileError!u64 {
    const d = types.descs.items[target];
    if (d.kind == .float) {
        const fv = std.fmt.parseFloat(f64, tok.text) catch return error.SyntaxError;
        return if (d.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(fv)))) else @bitCast(fv);
    }
    if (d.kind != .int) return error.TypeMismatch;
    return ops.packInt(d, std.fmt.parseInt(i128, tok.text, 0) catch return error.SyntaxError) catch return error.InvalidType;
}

fn compileSeq(fb: *FnB, lex: *Lexer, end: TokKind, expected: ?TypeId, tail: bool) CompileError!Res {
    var last: Res = .{ .s = NONE, .t = ty.UNIT };
    var any = false;
    while (lex.peek().kind != end) : (any = true) {
        if (lex.peek().kind == .eof) return error.SyntaxError;
        const saved = lex.pos;
        _ = try lex.captureForm();
        const is_last = lex.peek().kind == end;
        lex.pos = saved;
        last = try compileExpr(fb, lex, if (is_last) expected else null, is_last and tail);
    }
    return if (any) last else error.SyntaxError;
}

fn compileExpr(fb: *FnB, lex: *Lexer, expected: ?TypeId, tail: bool) CompileError!Res {
    const types = &fb.ctx.rt.types;
    const t = lex.next();
    const want_opt = if (expected) |e| types.descs.items[e].kind == .opt else false;
    const inner_exp = if (want_opt) types.descs.items[expected.?].inner else expected;
    const r: Res = switch (t.kind) {
        .int, .flt => blk: {
            const def_t = if (t.kind == .int) ty.I64 else ty.F64;
            const target = if (inner_exp) |e| (if (types.descs.items[e].kind == (if (t.kind == .int) ty.Kind.int else ty.Kind.float)) e else def_t) else def_t;
            break :blk .{ .s = try fb.b.allocImm(target, try parseLitBits(types, t, target)), .t = target };
        },
        .str, .raw => .{ .s = try fb.emitBytes(ty.TEXT, try readTextLit(fb.arena(), t)), .t = ty.TEXT },
        .sym => .{ .s = try fb.b.allocImm(ty.SYMBOL, try fb.ctx.rt.internSymbol(t.text)), .t = ty.SYMBOL },
        .ident => blk: {
            if (std.mem.eql(u8, t.text, "nil")) {
                const nt = if (want_opt) expected.? else ty.UNIT;
                break :blk .{ .s = try fb.b.allocImm(nt, 0), .t = nt };
            }
            if (std.mem.eql(u8, t.text, "true") or std.mem.eql(u8, t.text, "false")) break :blk .{ .s = try fb.b.allocImm(ty.BOOL, @intFromBool(t.text[0] == 't')), .t = ty.BOOL };
            const v = (try fb.lookup(t.text)) orelse {
                fb.ctx.rt.setErr("unbound '{s}'", .{t.text});
                return error.UnboundIdentifier;
            };
            if (v.kind != .slot) return error.InvalidForm;
            break :blk .{ .s = v.kind.slot, .t = fb.b.slotTy(v.kind.slot) };
        },
        .lbrack => try compileList(fb, lex, lex.tokOff(t), expected, tail, ""),
        else => {
            fb.ctx.rt.setErr("unexpected '{s}'", .{if (t.text.len > 0) t.text else "end of input"});
            return error.SyntaxError;
        },
    };
    if (r.t == ty.NEVER) return .{ .s = NONE, .t = expected orelse ty.NEVER };
    const e = expected orelse r.t;
    const out_s: u16 = if (r.t == e) r.s else if (types.descs.items[e].kind == .opt and r.t == types.descs.items[e].inner) blk: {
        if (r.s == NONE) return error.InvalidForm;
        if (!types.isBoxedOpt(e)) {
            const ns = try fb.b.allocSlot(e);
            try fb.b.emitMov(ns, r.s);
            break :blk ns;
        }
        break :blk try fb.emitRt(.opt_wrap, e, r.s, 0, e, 0);
    } else {
        fb.ctx.rt.setTypeErr(e, r.t);
        return error.TypeMismatch;
    };
    if (tail and out_s != NONE) try fb.b.emitRet(out_s);
    return .{ .s = if (tail) NONE else out_s, .t = e };
}

fn compileBinOperands(fb: *FnB, lex: *Lexer, exp_a: ?TypeId) CompileError!struct { u16, u16 } {
    const a_lit = lex.peek();
    const is_lit = a_lit.kind == .int or a_lit.kind == .flt;
    const a = try fb.val(lex, exp_a);
    const b = try fb.val(lex, if (is_lit) null else fb.b.slotTy(a));
    if (fb.b.slotTy(a) != fb.b.slotTy(b) and is_lit) {
        const imm = parseLitBits(&fb.ctx.rt.types, a_lit, fb.b.slotTy(b)) catch |e| {
            fb.ctx.rt.setTypeErr(fb.b.slotTy(a), fb.b.slotTy(b));
            return e;
        };
        fb.b.slots.items[a] = .{ .ty = fb.b.slotTy(b), .loc = .{ .imm = imm } };
    }
    if (fb.b.slotTy(a) == fb.b.slotTy(b)) return .{ a, b };
    fb.ctx.rt.setTypeErr(fb.b.slotTy(a), fb.b.slotTy(b));
    return error.TypeMismatch;
}

fn compileCallArgs(fb: *FnB, lex: *Lexer, param_tys: []const TypeId, out: *[MAX_ARITY]u16) CompileError!usize {
    var na: usize = 0;
    while (lex.peek().kind != .rbrack) : (na += 1) {
        if (na >= param_tys.len) {
            fb.ctx.rt.setErr("expected {d} args, got more", .{param_tys.len});
            return error.ArityMismatch;
        }
        out[na] = try fb.val(lex, param_tys[na]);
    }
    _ = lex.next();
    if (na == param_tys.len) return na;
    fb.ctx.rt.setErr("expected {d} args, got {d}", .{ param_tys.len, na });
    return error.ArityMismatch;
}

fn emitCmpBr(fb: *FnB, op: emit.Op, a: u16, b: u16) CompileError!usize {
    const types = &fb.ctx.rt.types;
    const at = fb.b.slotTy(a);
    if (emit.isFastScalar(types, at) or (op == .eq and types.descs.items[at].kind == .opt)) {
        const cc = try fb.b.emitCmpCond(op, a, b);
        fb.b.span_cost += 1;
        return fb.b.em.jcc(cc.invert());
    }
    return fb.b.emitBrFalse(try fb.emitRt(.bin, ty.BOOL, a, b, @backingInt(op), 0));
}

fn resolveImportSrc(fb: *FnB, sp: []const u8, nm: []const u8) CompileError![]const u8 {
    if (fb.ctx.pinned_imports) |pi| {
        for (pi) |imp| if (std.mem.eql(u8, imp.space, sp) and std.mem.eql(u8, imp.name, nm)) return imp.src;
        return error.UnboundIdentifier;
    }
    for (fb.ctx.imports.items) |imp| if (std.mem.eql(u8, imp.space, sp) and std.mem.eql(u8, imp.name, nm)) return imp.src;
    const r = fb.ctx.rt.src_resolver orelse return error.UnboundIdentifier;
    const msrc = r(fb.ctx.rt.src_ctx.?, sp, nm, fb.ctx.grants, fb.arena()) orelse return error.UnboundIdentifier;
    try fb.ctx.imports.append(fb.arena(), .{ .space = try fb.arena().dupe(u8, sp), .name = try fb.arena().dupe(u8, nm), .src = try fb.arena().dupe(u8, msrc) });
    return msrc;
}

fn compileList(fb: *FnB, lex: *Lexer, form_start: usize, expected: ?TypeId, tail: bool, bind_name: []const u8) CompileError!Res {
    const types = &fb.ctx.rt.types;
    if (fb.ctx.depth >= MAX_COMPILE_DEPTH) return error.SyntaxError;
    fb.ctx.depth += 1;
    defer fb.ctx.depth -= 1;

    if (lex.peek().kind == .ident) {
        const name = lex.peek().text;
        if (bin_ops.get(name)) |op| {
            _ = lex.next();
            const is_cmp = @backingInt(op) >= @backingInt(emit.Op.eq);
            const ab = try compileBinOperands(fb, lex, if (!is_cmp and expected != null and (types.isNumeric(expected.?) or types.isVec(expected.?))) expected else null);
            const at = fb.b.slotTy(ab[0]);
            if (!is_cmp and lex.peek().kind != .rbrack) {
                if (!types.isVec(at) or @backingInt(op) > @backingInt(emit.Op.div)) return error.TypeMismatch;
                const ed = types.descs.items[types.descs.items[at].inner];
                if (!((ed.kind == .float or ed.kind == .int) and (ed.bits == 32 or ed.bits == 64))) return error.TypeMismatch;
                const c = try fb.val(lex, at);
                _ = try lex.expect(.rbrack);
                return .{ .s = try fb.emitRt(.vector, at, ab[0], ab[1], c, @backingInt(op)), .t = at };
            }
            _ = try lex.expect(.rbrack);
            const ad = types.descs.items[at];
            if ((!is_cmp and !types.isNumeric(at)) or (ad.kind == .float and @backingInt(op) >= @backingInt(emit.Op.band) and !is_cmp) or (is_cmp and op != .eq and !types.isNumeric(at))) return error.TypeMismatch;
            const fast = emit.isFastScalar(types, at) or (op == .eq and ad.kind == .opt);
            if (is_cmp and fast) return .{ .s = try fb.b.emitCmp(op, ab[0], ab[1]), .t = ty.BOOL };
            if (fast and @backingInt(op) <= @backingInt(emit.Op.bxor) and (op != .div or at == ty.F64)) return .{ .s = try fb.b.emitBin(op, at, ab[0], ab[1]), .t = at };
            const rty = if (is_cmp) ty.BOOL else at;
            return .{ .s = try fb.emitRt(.bin, rty, ab[0], ab[1], @backingInt(op), 0), .t = rty };
        }
        if (std.meta.stringToEnum(Prim, name)) |p| {
            _ = lex.next();
            const res: Res = switch (p) {
                .lambda => return compileLambda(fb, lex, form_start, bind_name),
                .@"if" => return compileBranch(fb, lex, expected, tail, .@"if"),
                .when => return compileBranch(fb, lex, expected, tail, .when),
                .cond => return compileBranch(fb, lex, expected, tail, .cond),
                .case => return compileCase(fb, lex, expected, tail),
                .let, .type => blk: {
                    const nm = (try lex.expect(.ident)).text;
                    if (p == .type) try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .type_val = try parseType(fb, lex) } }) else {
                        const r = if (lex.peek().kind == .lbrack) try compileList(fb, lex, lex.tokOff(lex.next()), null, false, nm) else try compileExpr(fb, lex, null, false);
                        if (r.s == NONE) return error.InvalidForm;
                        try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .slot = r.s } });
                    }
                    break :blk .{ .s = if (tail) try fb.b.allocImm(ty.UNIT, 0) else NONE, .t = ty.UNIT };
                },
                .import => blk: {
                    const sp = (try lex.expect(.sym)).text;
                    const is_file = std.mem.eql(u8, sp, "file");
                    const nm = if (is_file) try readTextLit(fb.arena(), lex.next()) else (try lex.expect(.sym)).text;
                    if (std.mem.eql(u8, sp, "host")) {
                        const hb = try fb.ctx.rt.resolveHost(nm, fb.ctx.grants);
                        break :blk .{ .s = try fb.b.allocImm(hb.ty, hb.val.bits), .t = hb.ty };
                    }
                    const msrc = try resolveImportSrc(fb, sp, nm);
                    const sv = fb.vars.items.len;
                    defer fb.vars.items.len = sv;
                    var obuf: [64]u8 = undefined;
                    const mod_origin = std.fmt.bufPrint(&obuf, "{s}/{s}", .{ sp, nm }) catch nm;
                    const prev_origin = fb.ctx.origin;
                    fb.ctx.origin = mod_origin;
                    defer fb.ctx.origin = prev_origin;
                    var ml: Lexer = .{ .src = msrc };
                    errdefer if (fb.ctx.rt.err_line == 0) ml.captureErr(fb.ctx.rt, mod_origin);
                    break :blk try compileSeq(fb, &ml, .eof, expected, false);
                },
                .cast, .bits => blk: {
                    const v = try fb.val(lex, null);
                    const dt = try parseType(fb, lex);
                    const st = fb.b.slotTy(v);
                    if (p == .bits and (!types.isNumeric(st) or !types.isNumeric(dt) or types.bitWidth(st) != types.bitWidth(dt))) return error.TypeMismatch;
                    break :blk .{ .s = try fb.emitRt(.cast, dt, v, @intFromBool(p == .bits), dt, 0), .t = dt };
                },
                .vec => blk: {
                    const n = try fb.val(lex, ty.U64);
                    const init_src = try lex.captureForm();
                    const elem = try parseType(fb, lex);
                    var il: Lexer = .{ .src = init_src };
                    const dt = try types.internNode(elem);
                    break :blk .{ .s = try fb.emitRt(.node_dyn, dt, n, try fb.val(&il, elem), dt, 0), .t = dt };
                },
                .node => blk: {
                    const named = lex.peek().kind == .sym;
                    const exp_node = if (expected) |e| (if (types.descs.items[e].kind == .node and types.descs.items[e].fields.len > 0) e else null) else null;
                    var fs: [MAX_ARITY]ty.Field = undefined;
                    var vals: [MAX_ARITY]u16 = undefined;
                    var seen: u32 = 0;
                    var n: usize = 0;
                    while (lex.peek().kind != .rbrack) : (n += 1) {
                        if (n >= MAX_ARITY) return error.ArityMismatch;
                        const nm = if (named) (try lex.expect(.sym)).text else "";
                        const idx = if (named and exp_node != null) (types.fieldIndex(exp_node.?, nm) orelse return error.TypeMismatch) else n;
                        if (named) {
                            if (exp_node != null) {
                                if ((seen & (@as(u32, 1) << @intCast(idx))) != 0) return error.InvalidForm;
                                seen |= (@as(u32, 1) << @intCast(idx));
                            } else for (fs[0..n]) |prev| if (std.mem.eql(u8, prev.name, nm)) return error.InvalidForm;
                        }
                        const ef: ?TypeId = if (exp_node) |en| (if (idx < types.descs.items[en].fields.len) types.descs.items[en].fields[idx].ty else return error.TypeMismatch) else null;
                        vals[idx] = try fb.val(lex, ef);
                        fs[n] = .{ .name = nm, .ty = fb.b.slotTy(vals[idx]) };
                    }
                    if (exp_node) |en| if (n != types.descs.items[en].fields.len) return error.TypeMismatch;
                    const rty = exp_node orelse try types.intern(.node, fs[0..n], ty.UNIT);
                    const vp = if (n > 0) @intFromPtr((try fb.arena().dupe(u16, vals[0..n])).ptr) else 0;
                    break :blk .{ .s = try fb.emitRt(.node_fix, rty, 0, @intCast(n), rty, vp), .t = rty };
                },
                .get, .set => blk: {
                    const obj = try fb.val(lex, null);
                    const ot = fb.b.slotTy(obj);
                    const od = types.descs.items[ot];
                    if (ot == ty.TEXT or (od.kind == .node and od.fields.len == 0)) {
                        if (p == .set and ot == ty.TEXT) return error.TypeMismatch;
                        const et = if (ot == ty.TEXT) ty.U8 else od.inner;
                        const idx = try fb.val(lex, ty.U64);
                        break :blk if (p == .get) .{ .s = try fb.emitRt(.get, et, obj, idx, 0, 0), .t = et } else .{ .s = try fb.emitRt(.set, ot, obj, try fb.val(lex, et), idx, 0), .t = ot };
                    }
                    if (od.kind != .node) return error.TypeMismatch;
                    const kt = lex.next();
                    const fi = if (kt.kind == .sym) (types.fieldIndex(ot, kt.text) orelse return error.InvalidForm) else if (kt.kind == .int) (std.fmt.parseInt(usize, kt.text, 10) catch return error.InvalidForm) else return error.InvalidForm;
                    if (fi >= od.fields.len) return error.InvalidForm;
                    const ft = od.fields[fi].ty;
                    break :blk if (p == .get) .{ .s = try fb.b.emitFieldGet(obj, @intCast(fi), ft), .t = ft } else .{ .s = try fb.b.emitFieldSet(obj, @intCast(fi), try fb.val(lex, ft)), .t = ot };
                },
                .len => blk: {
                    const obj = try fb.val(lex, null);
                    const ot = fb.b.slotTy(obj);
                    if (ot != ty.TEXT and !types.isVec(ot)) return error.TypeMismatch;
                    break :blk .{ .s = try fb.b.emitLen(obj), .t = ty.U64 };
                },
                .view => blk: {
                    const a = try fb.val(lex, null);
                    const dt = try types.internNode(ty.U8);
                    break :blk .{ .s = try fb.emitRt(.view, dt, a, 0, fb.b.slotTy(a), dt), .t = dt };
                },
                .restore => blk: {
                    const a = try fb.val(lex, try types.internNode(ty.U8));
                    const dt = if (lex.peek().kind != .rbrack) try parseType(fb, lex) else (expected orelse ty.ANY);
                    break :blk .{ .s = try fb.emitRt(.restore, dt, a, 0, dt, 0), .t = dt };
                },
                .copy => blk: {
                    const av = try fb.arena().alloc(u16, 5);
                    av[0] = try fb.val(lex, null);
                    const dt = fb.b.slotTy(av[0]);
                    if (!types.isVec(dt)) return error.TypeMismatch;
                    for ([_]TypeId{ ty.U64, dt, ty.U64, ty.U64 }, 1..) |et, i| av[i] = try fb.val(lex, et);
                    break :blk .{ .s = try fb.emitRt(.copy, dt, 0, 0, @intFromPtr(av.ptr), 0), .t = dt };
                },
                .spawn => blk: {
                    const av = try fb.arena().alloc(u16, 4);
                    for ([_]?TypeId{ ty.TEXT, null, ty.U64, ty.U64 }, 0..) |et, i| av[i] = try fb.val(lex, et);
                    const et = fb.b.slotTy(av[1]);
                    if (et != ty.UNIT and (types.descs.items[et].kind != .node or types.descs.items[et].fields.len == 0)) return error.TypeMismatch;
                    break :blk .{ .s = try fb.emitRt(.spawn, ty.HANDLE, 0, 0, @intFromPtr(av.ptr), 0), .t = ty.HANDLE };
                },
                .step => blk: {
                    const ch = try fb.val(lex, ty.HANDLE);
                    const q = try fb.val(lex, ty.U64);
                    const rty = try types.intern(.node, &.{ .{ .name = "status", .ty = ty.SYMBOL }, .{ .name = "val", .ty = ty.ANY } }, ty.UNIT);
                    break :blk .{ .s = try fb.emitRt(.step, rty, ch, q, rty, 0), .t = rty };
                },
                .fail => {
                    const reason: u16 = if (lex.peek().kind != .rbrack) try fb.val(lex, ty.SYMBOL) else NONE;
                    _ = try lex.expect(.rbrack);
                    try fb.b.emitRtCall(@intFromPtr(&ops.rtOp), ops.pack(.fail, 0, reason, 0), 0, 0, 1, false, std.math.maxInt(u32));
                    return .{ .s = NONE, .t = ty.NEVER };
                },
            };
            _ = try lex.expect(.rbrack);
            return res;
        }
        if (tail and fb.self_name.len > 0 and std.mem.eql(u8, name, fb.self_name)) {
            _ = lex.next();
            var ptys: [MAX_ARITY]TypeId = undefined;
            for (0..fb.nparams) |pi| ptys[pi] = fb.b.slots.items[pi].ty;
            var args: [MAX_ARITY]u16 = undefined;
            try fb.b.emitTailSelf(args[0..try compileCallArgs(fb, lex, ptys[0..fb.nparams], &args)]);
            return .{ .s = NONE, .t = fb.ret_ty };
        }
    }

    const callee = try fb.val(lex, null);
    const cd = types.descs.items[fb.b.slotTy(callee)];
    if (cd.kind != .fn_type) return error.TypeMismatch;
    var ptys: [MAX_ARITY]TypeId = undefined;
    for (cd.fields, 0..) |f, fi| ptys[fi] = f.ty;
    var args: [MAX_ARITY]u16 = undefined;
    const na = try compileCallArgs(fb, lex, ptys[0..cd.fields.len], &args);
    const ap = if (na > 0) @intFromPtr((try fb.arena().dupe(u16, args[0..na])).ptr) else 0;
    const do_tail = tail and (expected == null or expected.? == cd.inner);
    const dst = try fb.emitRt(.call, cd.inner, callee, @intCast(na), ap, @intFromBool(do_tail));
    return .{ .s = if (do_tail) NONE else dst, .t = cd.inner };
}

fn compileLambda(fb: *FnB, lex: *Lexer, form_start: usize, sname: []const u8) CompileError!Res {
    _ = try lex.expect(.lbrack);
    var child: FnB = .{ .ctx = fb.ctx, .parent = fb, .self_name = sname, .src_line = lex.lineAt(form_start), .b = emit.Builder.init(fb.ctx.alloc, &fb.ctx.rt.types) };
    defer child.b.deinit();
    while (lex.peek().kind != .rbrack) : (child.nparams += 1) {
        if (child.nparams >= MAX_ARITY) return error.ArityMismatch;
        try child.vars.append(child.arena(), .{ .name = (try lex.expect(.ident)).text, .kind = .{ .slot = try child.b.allocSlot(try parseType(&child, lex)) } });
    }
    _ = lex.next();
    var forms: std.ArrayList([]const u8) = .empty;
    while (lex.peek().kind != .rbrack) try forms.append(fb.arena(), try lex.captureForm());
    _ = lex.next();
    if (forms.items.len < 2) return error.SyntaxError;
    var tl: Lexer = .{ .src = forms.items[forms.items.len - 1] };
    child.ret_ty = try parseType(&child, &tl);
    if (tl.peek().kind != .eof) return error.InvalidType;
    try child.b.begin(child.nparams);
    for (forms.items[0 .. forms.items.len - 1], 0..) |fsrc, i| {
        var fl: Lexer = .{ .src = fsrc };
        const is_last = i + 1 == forms.items.len - 1;
        _ = try compileExpr(&child, &fl, if (is_last) child.ret_ty else null, is_last);
    }
    const f = try child.finalize(child.ret_ty, lex.src[form_start..lex.pos]);
    const cp = if (child.caps.items.len > 0) @intFromPtr((try fb.arena().dupe(u16, child.caps.items)).ptr) else 0;
    return .{ .s = try fb.emitRt(.closure, f.sig, 0, @intCast(child.caps.items.len), @intFromPtr(f), cp), .t = f.sig };
}

const CondJump = struct { br_off: usize = 0, bind_name: []const u8 = "", bind_opt: u16 = NONE, bind_inner: TypeId = ty.UNIT };

fn compileCond(fb: *FnB, lex: *Lexer) CompileError!CondJump {
    const saved = lex.pos;
    if (lex.peek().kind == .lbrack) {
        _ = lex.next();
        const pk = lex.peek();
        if (pk.kind == .ident and std.mem.eql(u8, pk.text, "let")) {
            _ = lex.next();
            const nm = (try lex.expect(.ident)).text;
            const opt = try fb.val(lex, null);
            _ = try lex.expect(.rbrack);
            const od = fb.ctx.rt.types.descs.items[fb.b.slotTy(opt)];
            return if (od.kind == .opt) .{ .br_off = try fb.b.emitBrFalse(opt), .bind_name = nm, .bind_opt = opt, .bind_inner = od.inner } else error.TypeMismatch;
        }
        if (pk.kind == .ident) if (bin_ops.get(pk.text)) |op| if (@backingInt(op) >= @backingInt(emit.Op.eq)) {
            _ = lex.next();
            const ab = try compileBinOperands(fb, lex, null);
            _ = try lex.expect(.rbrack);
            if (op != .eq and !fb.ctx.rt.types.isNumeric(fb.b.slotTy(ab[0]))) return error.TypeMismatch;
            return .{ .br_off = try emitCmpBr(fb, op, ab[0], ab[1]) };
        };
        lex.pos = saved;
    }
    return .{ .br_off = try fb.b.emitBrFalse(try fb.val(lex, ty.BOOL)) };
}

const Branch = struct {
    res_ty: ?TypeId,
    out: u16 = NONE,
    jumps: [32]usize = undefined,
    nj: usize = 0,
    tail: bool,
    total: bool,

    fn runArm(self: *Branch, fb: *FnB, lex: *Lexer, cj: CondJump, seq: bool, is_last: bool, saved_live: u256, saved_init: u256) CompileError!void {
        const sv = fb.vars.items.len;
        defer fb.vars.items.len = sv;
        if (cj.bind_opt != NONE) {
            const val_s = try fb.b.allocSlot(cj.bind_inner);
            try fb.b.emitMov(val_s, if (!fb.ctx.rt.types.isBoxedOpt(fb.b.slotTy(cj.bind_opt))) cj.bind_opt else try fb.b.emitFieldGet(cj.bind_opt, 0, cj.bind_inner));
            try fb.vars.append(fb.arena(), .{ .name = cj.bind_name, .kind = .{ .slot = val_s } });
        }
        const exp = if (!self.total) (if (self.tail) ty.UNIT else null) else self.res_ty;
        const r = if (seq) try compileSeq(fb, lex, .rbrack, exp, self.tail) else try compileExpr(fb, lex, exp, self.tail);
        if (!self.total) {
            if (self.tail and r.t != ty.UNIT and r.t != ty.NEVER) return error.TypeMismatch;
        } else {
            if (r.t != ty.NEVER) {
                if (self.res_ty == null or self.res_ty.? == ty.NEVER) self.res_ty = r.t else if (r.t != self.res_ty.?) return error.TypeMismatch;
            }
            if (!self.tail and r.s != NONE) {
                if (self.out == NONE and is_last) self.out = r.s else {
                    if (self.out == NONE) self.out = try fb.b.allocSlot(self.res_ty.?);
                    try fb.b.emitMov(self.out, r.s);
                }
            }
        }
        fb.b.live_refs = saved_live;
        fb.b.init_slots = saved_init;
        if (!self.tail and r.s != NONE and self.out != NONE) fb.b.markLive(self.out);
    }
    fn endArm(self: *Branch, fb: *FnB, br_off: usize, post_cmp: u32, saved_live: u256, saved_init: u256) CompileError!void {
        if (!self.tail) {
            if (self.nj >= self.jumps.len) return error.InvalidForm;
            try fb.b.flushCost(0, .yield, fb.b.live_refs, fb.b.init_slots);
            self.jumps[self.nj] = try fb.b.em.jmp();
            self.nj += 1;
        }
        try fb.b.em.patch(br_off, fb.b.em.pos());
        fb.b.span_cost = post_cmp;
        fb.b.live_refs = saved_live;
        fb.b.init_slots = saved_init;
    }
    fn finish(self: *Branch, fb: *FnB) CompileError!Res {
        if (!self.total) {
            const nil_s = try fb.b.allocImm(ty.UNIT, 0);
            if (self.tail) try fb.b.emitRet(nil_s) else self.out = nil_s;
            self.res_ty = ty.UNIT;
        }
        for (self.jumps[0..self.nj]) |jp| try fb.b.em.patch(jp, fb.b.em.pos());
        if (self.out != NONE) fb.b.markLive(self.out);
        return .{ .s = self.out, .t = self.res_ty orelse ty.NEVER };
    }
};

fn compileBranch(fb: *FnB, lex: *Lexer, expected: ?TypeId, tail: bool, comptime kind: enum { @"if", when, cond }) CompileError!Res {
    if (kind == .when and expected != null and expected.? != ty.UNIT and expected.? != ty.NEVER) return error.TypeMismatch;
    const saved_live = fb.b.live_refs;
    const saved_init = fb.b.init_slots;
    if (kind != .cond) {
        const cj = try compileCond(fb, lex);
        const post_cmp = fb.b.span_cost;
        var br: Branch = .{ .res_ty = if (kind == .@"if") expected else ty.UNIT, .tail = tail, .total = kind == .@"if" };
        try br.runArm(fb, lex, cj, kind == .when, false, saved_live, saved_init);
        try br.endArm(fb, cj.br_off, post_cmp, saved_live, saved_init);
        if (kind == .@"if") try br.runArm(fb, lex, .{}, false, true, saved_live, saved_init);
        _ = try lex.expect(.rbrack);
        return br.finish(fb);
    }
    var br: Branch = .{ .res_ty = expected, .tail = tail, .total = true };
    var has_else = false;
    var n: usize = 0;
    while (lex.peek().kind != .rbrack) : (n += 1) {
        _ = try lex.expect(.lbrack);
        if (lex.peek().kind == .ident and std.mem.eql(u8, lex.peek().text, "else")) {
            _ = lex.next();
            has_else = true;
            try br.runArm(fb, lex, .{}, true, true, saved_live, saved_init);
            _ = try lex.expect(.rbrack);
            if (lex.peek().kind != .rbrack) return error.SyntaxError;
            break;
        }
        const cj = try compileCond(fb, lex);
        const post_cmp = fb.b.span_cost;
        try br.runArm(fb, lex, cj, true, false, saved_live, saved_init);
        _ = try lex.expect(.rbrack);
        try br.endArm(fb, cj.br_off, post_cmp, saved_live, saved_init);
    }
    _ = try lex.expect(.rbrack);
    if (n == 0) return error.SyntaxError;
    br.total = has_else;
    if (!br.total and expected != null and expected.? != ty.UNIT and expected.? != ty.NEVER) return error.TypeMismatch;
    return br.finish(fb);
}

fn compileCase(fb: *FnB, lex: *Lexer, expected: ?TypeId, tail: bool) CompileError!Res {
    const types = &fb.ctx.rt.types;
    const sv = try fb.val(lex, null);
    const st = fb.b.slotTy(sv);
    const sd = types.descs.items[st];
    if (sd.kind != .int and sd.kind != .bool and sd.kind != .symbol and sd.kind != .text) return error.TypeMismatch;
    const saved_live = fb.b.live_refs;
    const saved_init = fb.b.init_slots;
    var br: Branch = .{ .res_ty = expected, .tail = tail, .total = true };
    var seen_bits: [32]u64 = undefined;
    var seen_strs: [32][]const u8 = undefined;
    var nseen: usize = 0;
    var exhaustive = false;
    var n: usize = 0;
    while (lex.peek().kind != .rbrack) : (n += 1) {
        _ = try lex.expect(.lbrack);
        if (lex.peek().kind == .ident and std.mem.eql(u8, lex.peek().text, "else")) {
            _ = lex.next();
            exhaustive = true;
            try br.runArm(fb, lex, .{}, true, true, saved_live, saved_init);
            _ = try lex.expect(.rbrack);
            if (lex.peek().kind != .rbrack) return error.SyntaxError;
            break;
        }
        const kt = lex.next();
        const ks: u16 = if (sd.kind == .text) blk: {
            const bs = try readTextLit(fb.arena(), kt);
            for (seen_strs[0..nseen]) |prev| if (std.mem.eql(u8, prev, bs)) return error.InvalidForm;
            if (nseen >= seen_strs.len) return error.InvalidForm;
            seen_strs[nseen] = bs;
            nseen += 1;
            break :blk try fb.emitBytes(ty.TEXT, bs);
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
        const last_bool = sd.kind == .bool and nseen == 2;
        const br_off: usize = if (last_bool) 0 else try emitCmpBr(fb, .eq, sv, ks);
        const post_cmp = fb.b.span_cost;
        try br.runArm(fb, lex, .{}, true, last_bool, saved_live, saved_init);
        _ = try lex.expect(.rbrack);
        if (last_bool) {
            exhaustive = true;
        } else try br.endArm(fb, br_off, post_cmp, saved_live, saved_init);
    }
    _ = try lex.expect(.rbrack);
    if (n == 0) return error.SyntaxError;
    br.total = exhaustive;
    if (!br.total and expected != null and expected.? != ty.UNIT and expected.? != ty.NEVER) return error.TypeMismatch;
    return br.finish(fb);
}

pub fn compileWithGrants(rt: *elu.Runtime, alloc: std.mem.Allocator, src: []const u8, expected: ?TypeId, bindings: []const Binding, allowed_grants: u64, env: Env, pinned_imports: ?[]const emit.Import, max_bytes: usize) CompileError!*Fn {
    rt.err_line = 0;
    rt.err_col = 0;
    rt.err_span = 1;
    rt.err_len = 0;
    rt.err_origin_len = 0;
    rt.err_src_len = 0;
    const mm = rt.mark();
    errdefer rt.rollback(mm);
    const root_origin: []const u8 = if (env == .graph) "<spawn>" else "<main>";
    var lex: Lexer = .{ .src = src };
    errdefer if (rt.err_line == 0) lex.captureErr(rt, root_origin);
    const unit = try emit.CodeUnit.create(rt, max_bytes);
    errdefer unit.release();
    const ua = unit.arena.allocator();
    unit.root_src = try ua.dupe(u8, src);
    unit.expected = expected;
    unit.has_ext_bindings = bindings.len > 0 or env == .live;
    var stage: emit.Stage = .{ .alloc = alloc, .unit = unit };
    defer stage.deinit();
    var ctx: CompCtx = .{ .rt = rt, .alloc = alloc, .stage = &stage, .bindings = bindings, .grants = allowed_grants, .origin = root_origin, .pinned_imports = pinned_imports };
    var fb: FnB = .{ .ctx = &ctx, .ret_ty = expected orelse ty.UNIT, .b = emit.Builder.init(alloc, &rt.types) };
    defer fb.b.deinit();
    var env_ty: ?TypeId = null;
    var env_slot: u16 = 0;
    switch (env) {
        .none => try fb.b.begin(0),
        .live => |et| {
            _ = try fb.b.allocSlot(et);
            fb.nparams = 1;
            try fb.b.begin(1);
            env_ty = et;
        },
        .graph => |eg_src| {
            try fb.b.begin(0);
            if (eg_src.len > 0) {
                const et = graph.peekRootType(rt, alloc, eg_src) catch return error.InvalidType;
                unit.env_graph = try ua.dupe(u8, eg_src);
                const bs = try fb.emitBytes(try rt.types.internNode(ty.U8), unit.env_graph);
                env_slot = try fb.emitRt(.restore, et, bs, 0, et, 0);
                env_ty = et;
            }
        },
    }
    if (env_ty) |et| {
        const ed = rt.types.descs.items[et];
        if (ed.kind != .node or ed.fields.len == 0) return error.TypeMismatch;
        for (ed.fields, 0..) |ef, fi| try fb.vars.append(ua, .{ .name = ef.name, .kind = .{ .slot = try fb.b.emitFieldGet(env_slot, @intCast(fi), ef.ty) } });
    }
    const last = try compileSeq(&fb, &lex, .eof, expected, true);
    unit.imports = if (pinned_imports) |pi| blk: {
        const imps = try ua.alloc(emit.Import, pi.len);
        for (pi, 0..) |imp, i| imps[i] = .{ .space = try ua.dupe(u8, imp.space), .name = try ua.dupe(u8, imp.name), .src = try ua.dupe(u8, imp.src) };
        break :blk imps;
    } else ctx.imports.items;
    const f = try fb.finalize(expected orelse last.t, src);
    try stage.commit(elu.MAX_CODE_BYTES);
    return f;
}
