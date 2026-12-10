const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const emit = @import("emit.zig");
const graph = @import("graph.zig");

const TypeId = ty.TypeId;
const Fn = emit.Fn;
const NONE = emit.NONE;
const MAX_ARITY = emit.MAX_ARITY;
const MAX_COMPILE_DEPTH: usize = 128;

pub const CompileError = error{ SyntaxError, UnboundIdentifier, TypeMismatch, ArityMismatch, InvalidForm, InvalidType, AuthorityDenied, InvalidUtf8, OutOfMemory };
pub const Env = union(enum) { none, graph: []const u8, live: TypeId };
pub const CompileOpts = struct { expected: ?TypeId = null, grants: elu.Grants = elu.ALL_GRANTS, env: Env = .none, pinned_imports: ?[]const emit.Import = null, max_bytes: usize = std.math.maxInt(usize), diag: ?*elu.Diag = null };

const Res = struct { s: u16, t: TypeId, fn_meta: ?*const Fn = null };
const NodeKind = enum { list, ident, sym, str, raw, int, flt };
const Node = struct { kind: NodeKind, text: []const u8 = "", items: []const Node = &.{}, off: u32 = 0, len: u16 = 1, end_off: u32 = 0 };

fn lineAt(src: []const u8, off: usize) u32 {
    return @intCast(std.mem.count(u8, src[0..@min(off, src.len)], "\n") + 1);
}
fn captureErr(src: []const u8, off_u32: u32, span_u16: u16, diag: *elu.Diag, origin: []const u8) void {
    const off = @min(@as(usize, off_u32), src.len);
    const pre = src[0..off];
    const line_start: usize = if (std.mem.lastIndexOfScalar(u8, pre, '\n')) |nl| nl + 1 else 0;
    const line_end: usize = std.mem.indexOfScalarPos(u8, src, line_start, '\n') orelse src.len;
    diag.setLoc(origin, @intCast(std.mem.count(u8, pre, "\n") + 1), @intCast(off - line_start + 1), @intCast(@min(@as(usize, span_u16), @max(@as(usize, 1), line_end -| off))), src[line_start..line_end]);
}

const Parser = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    depth: usize = 0,
    err_off: u32 = 0,
    err_len: u16 = 1,
    fn skipWs(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') self.pos += 1 else if (c == '#') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            } else break;
        }
    }
    fn parseList(self: *Parser, until_close: bool) CompileError![]const Node {
        var out: std.ArrayList(Node) = .empty;
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len) {
                self.err_off = @intCast(self.src.len);
                self.err_len = 1;
                return if (until_close) error.SyntaxError else out.items;
            }
            if (self.src[self.pos] == ']') {
                self.err_off = @intCast(self.pos);
                self.err_len = 1;
                if (!until_close) return error.SyntaxError;
                self.pos += 1;
                return out.items;
            }
            try out.append(self.alloc, try self.parseOne());
        }
    }
    fn parseOne(self: *Parser) CompileError!Node {
        const s = self.pos;
        const c = self.src[s];
        if (c == '[') {
            if (self.depth >= MAX_COMPILE_DEPTH) {
                self.err_off = @intCast(s);
                return error.SyntaxError;
            }
            self.pos += 1;
            self.depth += 1;
            const items = try self.parseList(true);
            self.depth -= 1;
            return .{ .kind = .list, .items = items, .off = @intCast(s), .len = 1, .end_off = @intCast(self.pos) };
        }
        if (c == '"') {
            self.pos += 1;
            while (self.pos < self.src.len and self.src[self.pos] != '"') : (self.pos += 1) if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 1;
            };
            if (self.pos < self.src.len) self.pos += 1;
            return .{ .kind = .str, .text = self.src[s..self.pos], .off = @intCast(s), .len = @intCast(@min(self.pos - s, 160)), .end_off = @intCast(self.pos) };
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
            return .{ .kind = .raw, .text = self.src[s..self.pos], .off = @intCast(s), .len = @intCast(@min(self.pos - s, 160)), .end_off = @intCast(self.pos) };
        }
        while (self.pos < self.src.len and std.mem.indexOfScalar(u8, " \t\r\n[]#\"`", self.src[self.pos]) == null) self.pos += 1;
        const txt = self.src[s..self.pos];
        const tlen: u16 = @intCast(@min(txt.len, 160));
        if (txt[0] == ':') return .{ .kind = .sym, .text = txt[1..], .off = @intCast(s), .len = tlen, .end_off = @intCast(self.pos) };
        const d0 = if (txt[0] == '-' and txt.len > 1) txt[1] else txt[0];
        const kind: NodeKind = if (d0 >= '0' and d0 <= '9') (if (std.mem.indexOfAny(u8, txt, ".eE") != null and !(txt.len > 2 and txt[0] == '0' and (txt[1] == 'x' or txt[1] == 'X'))) .flt else .int) else .ident;
        return .{ .kind = kind, .text = txt, .off = @intCast(s), .len = tlen, .end_off = @intCast(self.pos) };
    }
};

const bin_ops = std.StaticStringMap(emit.Op).initComptime(.{ .{ "+", .add }, .{ "-", .sub }, .{ "*", .mul }, .{ "/", .div }, .{ "%", .rem }, .{ "band", .band }, .{ "bor", .bor }, .{ "bxor", .bxor }, .{ "shl", .shl }, .{ "shr", .shr }, .{ "=", .eq }, .{ "<", .lt }, .{ "<=", .le } });
const prim_types = std.StaticStringMap(TypeId).initComptime(.{ .{ "void", ty.UNIT }, .{ "bool", ty.BOOL }, .{ "symbol", ty.SYMBOL }, .{ "text", ty.TEXT }, .{ "never", ty.NEVER }, .{ "any", ty.ANY }, .{ "f32", ty.F32 }, .{ "f64", ty.F64 }, .{ "handle", ty.HANDLE } });
const Prim = enum { let, type, lambda, @"if", when, cond, case, import, cast, bits, vec, node, put, len, copy, clone, spawn, step, view, restore, fail };
const Var = struct { name: []const u8, kind: union(enum) { slot: u16, type_val: TypeId }, pure_fn: bool = false, fn_mut: u32 = 0 };
const ModEntry = struct { space: []const u8, name: []const u8, f: *emit.Fn, rty: TypeId };

const CompCtx = struct {
    rt: *elu.Runtime,
    alloc: std.mem.Allocator,
    unit: *emit.CodeUnit,
    opts: CompileOpts,
    diag: *elu.Diag,
    origin: []const u8 = "<main>",
    cur_src: []const u8 = "",
    last_node: Node = .{ .kind = .ident },
    code_buf: std.ArrayList(u8) = .empty,
    pending: std.ArrayList(emit.CodeUnit.PendingFn) = .empty,
    imports: std.ArrayList(emit.Import) = .empty,
    mods: std.ArrayList(ModEntry) = .empty,
    depth: usize = 0,
    fn deinit(self: *CompCtx) void {
        self.code_buf.deinit(self.alloc);
        self.pending.deinit(self.alloc);
    }
    fn mark(self: *CompCtx, n: Node) void {
        self.last_node = n;
    }
    fn expectKind(self: *CompCtx, n: Node, k: NodeKind) CompileError!Node {
        self.mark(n);
        return if (n.kind == k) n else error.SyntaxError;
    }
};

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
    cap_slots: std.ArrayList(u16) = .empty,
    fresh_vecs: std.ArrayList(u16) = .empty,
    mut_mask: u32 = 0,
    has_effect: bool = false,

    fn arena(self: *const FnB) std.mem.Allocator {
        return self.ctx.unit.arena.allocator();
    }
    fn val(self: *FnB, n: Node, expected: ?TypeId) CompileError!u16 {
        const r = try compileExpr(self, n, expected, false, "");
        return if (r.s == NONE) error.InvalidForm else r.s;
    }
    fn selfSig(self: *FnB, rty: TypeId) !TypeId {
        var pfs: [MAX_ARITY]ty.Field = undefined;
        for (0..self.nparams) |pi| pfs[pi] = .{ .ty = self.b.slots.items[pi].ty };
        return self.ctx.rt.types.intern(.fn_type, pfs[0..self.nparams], rty);
    }
    fn emitRt(self: *FnB, tag: elu.OpTag, rty: TypeId, a: u16, x: u16, bv: u64, cv: u64) !u16 {
        const dst = try self.b.allocSlot(rty);
        const res = (tag == .call and cv == 0) or tag == .step;
        try self.b.emitRtCall(@intFromPtr(&elu.rtOp), elu.packOp(tag, dst, a, x), bv, cv, 1, res, if (res) dst else std.math.maxInt(u32));
        return dst;
    }
    fn emitBytes(self: *FnB, dt: TypeId, bs: []const u8) !u16 {
        return self.emitRt(.bytes, dt, 0, @intCast(dt), @intFromPtr(bs.ptr), bs.len);
    }
    fn findVar(self: *const FnB, name: []const u8, want_type: bool) ?Var {
        var cur: ?*const FnB = self;
        while (cur) |f| : (cur = if (want_type) f.parent else null) {
            var i = f.vars.items.len;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, f.vars.items[i].name, name) and (!want_type or f.vars.items[i].kind == .type_val)) return f.vars.items[i];
            }
        }
        return null;
    }
    fn lookup(self: *FnB, name: []const u8) !?Var {
        if (self.findVar(name, false)) |v| return v;
        if (self.self_name.len > 0 and std.mem.eql(u8, self.self_name, name)) return .{ .name = name, .kind = .{ .slot = try self.emitRt(.load_self, try self.selfSig(self.ret_ty), 0, 0, 0, 0) } };
        if (self.parent) |par| if (try par.lookup(name)) |pv| {
            if (pv.kind == .type_val) return pv;
            const psl = par.b.slots.items[pv.kind.slot];
            if (psl.loc == .imm) return .{ .name = name, .kind = .{ .slot = try self.b.allocImm(psl.ty, psl.loc.imm) } };
            const ci: u16 = @intCast(std.mem.indexOfScalar(u16, self.caps.items, pv.kind.slot) orelse blk: {
                try self.caps.append(self.arena(), pv.kind.slot);
                break :blk self.caps.items.len - 1;
            });
            const cs = try self.emitRt(.load_cap, psl.ty, ci, 0, 0, 0);
            try self.cap_slots.append(self.arena(), cs);
            return .{ .name = name, .kind = .{ .slot = cs }, .pure_fn = pv.pure_fn, .fn_mut = pv.fn_mut };
        };
        return null;
    }
    fn finalize(self: *FnB, rty: TypeId, src: []const u8) !*Fn {
        const cap_tys = try self.arena().alloc(TypeId, self.caps.items.len);
        if (self.parent) |par| for (self.caps.items, 0..) |cs, i| {
            cap_tys[i] = par.b.slots.items[cs].ty;
        };
        const fn_name = if (self.self_name.len > 0) self.self_name else if (self.parent == null) "<entry>" else "<lambda>";
        return self.b.finish(self.ctx.unit, &self.ctx.code_buf, &self.ctx.pending, .{ .sig = try self.selfSig(rty), .captures = cap_tys, .src = src, .origin = self.ctx.origin, .name = fn_name, .src_line = self.src_line, .mut_mask = self.mut_mask, .has_effect = self.has_effect });
    }
    fn noteWrite(self: *FnB, slot: u16) void {
        if (slot < self.nparams) {
            const st = self.b.slotTy(slot);
            if (self.ctx.rt.types.isVec(st) and !self.ctx.rt.types.isRef(self.ctx.rt.types.get(st).inner)) self.mut_mask |= (@as(u32, 1) << @intCast(slot)) else self.has_effect = true;
        } else if (std.mem.indexOfScalar(u16, self.fresh_vecs.items, slot) == null) self.has_effect = true;
    }
};

fn bodyHasHardEffect(nodes: []const Node) bool {
    for (nodes) |n| if (n.kind == .list and n.items.len > 0) {
        if (n.items[0].kind == .ident) {
            const k = n.items[0].text;
            if (std.mem.eql(u8, k, "import") or std.mem.eql(u8, k, "spawn") or std.mem.eql(u8, k, "step") or std.mem.eql(u8, k, "view") or std.mem.eql(u8, k, "restore") or std.mem.eql(u8, k, "fail")) return true;
        }
        if (bodyHasHardEffect(n.items)) return true;
    };
    return false;
}
fn findVarUp(fb: *const FnB, name: []const u8) ?Var {
    var cur: ?*const FnB = fb;
    while (cur) |f| : (cur = f.parent) if (f.findVar(name, false)) |v| return v;
    return null;
}
fn isPureCallee(fb: *const FnB, n: Node) bool {
    if (n.kind != .list or n.items.len == 0 or n.items[0].kind != .ident) return false;
    const nm = n.items[0].text;
    if (bin_ops.get(nm) != null or std.meta.stringToEnum(Prim, nm) != null) return false;
    if (fb.self_name.len > 0 and std.mem.eql(u8, fb.self_name, nm)) return !fb.has_effect;
    return if (findVarUp(fb, nm)) |v| v.pure_fn else false;
}
fn noteCalleeEffects(fb: *FnB, callee_n: Node, args: []const u16) void {
    if (callee_n.kind == .ident) {
        if (fb.self_name.len > 0 and std.mem.eql(u8, fb.self_name, callee_n.text)) return;
        if (findVarUp(fb, callee_n.text)) |v| if (v.pure_fn) {
            if (v.fn_mut != 0) for (args, 0..) |as, i| if (i < 32 and (v.fn_mut & (@as(u32, 1) << @intCast(i))) != 0) fb.noteWrite(as);
            return;
        };
    }
    fb.has_effect = true;
}

fn tryCompileParGroup(fb: *FnB, nodes: []const Node, exps: ?[]const TypeId, out: []u16) CompileError!bool {
    const k = nodes.len;
    if (k < 2 or k > 8) return false;
    for (nodes) |n| if (!isPureCallee(fb, n)) return false;
    const types = &fb.ctx.rt.types;
    var cs: [8]u16 = undefined;
    var rts: [8]TypeId = undefined;
    var alists: [8][]const u16 = undefined;
    for (nodes, 0..) |n, i| {
        cs[i] = try fb.val(n.items[0], null);
        const cd = types.get(fb.b.slotTy(cs[i]));
        if (cd.kind != .fn_type or n.items.len - 1 != cd.fields.len) return false;
        if (exps) |es| if (es[i] != cd.inner) return false;
        rts[i] = cd.inner;
        var pt: [MAX_ARITY]TypeId = undefined;
        var av: [MAX_ARITY]u16 = undefined;
        for (cd.fields, 0..) |f, fi| pt[fi] = f.ty;
        const na = try compileCallArgs(fb, n.items[1..], pt[0..cd.fields.len], &av);
        noteCalleeEffects(fb, n.items[0], av[0..na]);
        alists[i] = try fb.arena().dupe(u16, av[0..na]);
    }
    for (0..k) |i| out[i] = try fb.b.allocSlot(rts[i]);
    const spec = try fb.arena().create(elu.ParGroupSpec);
    spec.* = .{ .callees = try fb.arena().dupe(u16, cs[0..k]), .arg_lists = try fb.arena().dupe([]const u16, alists[0..k]), .dsts = try fb.arena().dupe(u16, out[0..k]) };
    const skip_seq = try fb.b.emitBrFalse(try fb.emitRt(.par_group, ty.BOOL, 0, 0, @intFromPtr(spec), 0));
    for (0..k) |i| {
        const na = spec.arg_lists[i].len;
        try fb.b.emitMov(out[i], try fb.emitRt(.call, rts[i], cs[i], @intCast(na), if (na > 0) @intFromPtr(spec.arg_lists[i].ptr) else 0, 0));
    }
    try fb.b.patchHere(skip_seq);
    return true;
}

fn parseTypeName(fb: *FnB, name: []const u8) CompileError!TypeId {
    if (fb.ctx.depth >= MAX_COMPILE_DEPTH) return error.SyntaxError;
    fb.ctx.depth += 1;
    defer fb.ctx.depth -= 1;
    const types = &fb.ctx.rt.types;
    if (name.len > 1 and name[0] == '?') return types.internOpt(try parseTypeName(fb, name[1..]));
    if (prim_types.get(name)) |pt| return pt;
    if (name.len >= 2 and (name[0] == 'i' or name[0] == 'u')) if (std.fmt.parseInt(u8, name[1..], 10)) |w| {
        if (w >= 1 and w <= 64) return types.internInt(name[0] == 'i', w);
    } else |_| {};
    if (fb.findVar(name, true)) |v| return v.kind.type_val;
    fb.ctx.diag.set("unknown type '{s}'", .{name});
    return error.InvalidType;
}
fn parseType(fb: *FnB, n: Node) CompileError!TypeId {
    fb.ctx.mark(n);
    if (fb.ctx.depth >= MAX_COMPILE_DEPTH) return error.SyntaxError;
    fb.ctx.depth += 1;
    defer fb.ctx.depth -= 1;
    const types = &fb.ctx.rt.types;
    if (n.kind == .ident) return parseTypeName(fb, n.text);
    if (n.kind != .list or n.items.len == 0 or n.items[0].kind != .ident) return error.InvalidType;
    const h = n.items[0].text;
    if (std.mem.eql(u8, h, "vec")) return if (n.items.len == 2) types.internNode(try parseType(fb, n.items[1])) else error.InvalidType;
    var fs: std.ArrayList(ty.Field) = .empty;
    if (std.mem.eql(u8, h, "node")) {
        var i: usize = 1;
        while (i < n.items.len) : (i += 1) {
            const nm = if (n.items[i].kind == .sym) blk: {
                i += 1;
                if (i >= n.items.len) return error.InvalidType;
                break :blk n.items[i - 1].text;
            } else "";
            if (nm.len > 0) for (fs.items) |prev| if (std.mem.eql(u8, prev.name, nm)) return error.InvalidType;
            try fs.append(fb.arena(), .{ .name = nm, .ty = try parseType(fb, n.items[i]) });
        }
        return types.intern(.node, fs.items, ty.UNIT);
    }
    if (std.mem.eql(u8, h, "fn")) {
        if (n.items.len != 3 or n.items[1].kind != .list) return error.InvalidType;
        if (n.items[1].items.len > MAX_ARITY) return error.ArityMismatch;
        for (n.items[1].items) |pn| try fs.append(fb.arena(), .{ .ty = try parseType(fb, pn) });
        return types.intern(.fn_type, fs.items, try parseType(fb, n.items[2]));
    }
    return error.InvalidType;
}
fn readTextLit(alloc: std.mem.Allocator, n: Node) CompileError![]const u8 {
    if (n.kind == .raw) {
        var nq: usize = 0;
        while (nq < n.text.len and n.text[nq] == '`') : (nq += 1) {}
        if (nq == 0 or n.text.len < nq * 2) return error.SyntaxError;
        for (n.text[n.text.len - nq ..]) |ch| if (ch != '`') return error.SyntaxError;
        const inner = std.mem.trim(u8, n.text[nq .. n.text.len - nq], " \t\r\n");
        return if (std.unicode.utf8ValidateSlice(inner)) try alloc.dupe(u8, inner) else error.InvalidUtf8;
    }
    if (n.kind != .str or n.text.len < 2 or n.text[0] != '"' or n.text[n.text.len - 1] != '"') return error.SyntaxError;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i + 1 < n.text.len) : (i += 1) {
        if (n.text[i] == '\\' and i + 2 < n.text.len) {
            i += 1;
            try out.append(alloc, switch (n.text[i]) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                '\\' => '\\',
                '"' => '"',
                else => n.text[i],
            });
        } else try out.append(alloc, n.text[i]);
    }
    return if (std.unicode.utf8ValidateSlice(out.items)) out.items else error.InvalidUtf8;
}
fn parseLitBits(types: *const ty.Table, n: Node, target: TypeId) CompileError!u64 {
    const d = types.get(target);
    if (d.kind == .float) {
        const fv = std.fmt.parseFloat(f64, n.text) catch return error.SyntaxError;
        return if (d.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(fv)))) else @bitCast(fv);
    }
    if (d.kind != .int) return error.TypeMismatch;
    return elu.packInt(d, std.fmt.parseInt(i128, n.text, 0) catch return error.SyntaxError) catch return error.InvalidType;
}

fn compileNodeBody(fb: *FnB, nodes: []const Node, is_root: bool, expected: ?TypeId, tail: bool, is_node_form: bool) CompileError!Res {
    const types = &fb.ctx.rt.types;
    const exp_node = if (expected) |e| (if (types.isRecord(e)) e else null) else null;
    var fs: std.ArrayList(ty.Field) = .empty;
    var vals: std.ArrayList(u16) = .empty;
    var seen: std.ArrayList(bool) = .empty;
    if (exp_node) |en| {
        const nexp = types.get(en).fields.len;
        try vals.resize(fb.arena(), nexp);
        try seen.resize(fb.arena(), nexp);
        @memset(seen.items, false);
    }
    var nf: usize = 0;
    var named = false;
    var last: Res = .{ .s = NONE, .t = ty.UNIT };
    var i: usize = 0;
    while (i < nodes.len) : (i += 1) {
        const cur = nodes[i];
        if (cur.kind == .list and cur.items.len > 0 and cur.items[0].kind == .ident and (std.mem.eql(u8, cur.items[0].text, "let") or std.mem.eql(u8, cur.items[0].text, "type"))) {
            last = try compileExpr(fb, cur, null, false, "");
            continue;
        }
        const is_field = cur.kind == .sym and (is_node_form or nf > 0 or (is_root and i + 1 < nodes.len));
        if (is_field or (is_node_form and !named)) {
            if (nf == 0) named = is_field;
            const nm = if (named) blk: {
                const s = (try fb.ctx.expectKind(cur, .sym)).text;
                i += 1;
                if (i >= nodes.len) return error.SyntaxError;
                break :blk s;
            } else "";
            const idx = if (named and exp_node != null) (types.fieldIndex(exp_node.?, nm) orelse return error.TypeMismatch) else nf;
            if (named) {
                if (exp_node != null) {
                    if (seen.items[idx]) return error.InvalidForm;
                    seen.items[idx] = true;
                } else for (fs.items) |prev| if (std.mem.eql(u8, prev.name, nm)) return error.InvalidForm;
            }
            const ef: ?TypeId = if (exp_node) |en| (if (idx < types.get(en).fields.len) types.get(en).fields[idx].ty else return error.TypeMismatch) else null;
            const vs = (try compileExpr(fb, nodes[i], ef, false, nm)).s;
            if (vs == NONE) return error.InvalidForm;
            if (exp_node != null) vals.items[idx] = vs else try vals.append(fb.arena(), vs);
            try fs.append(fb.arena(), .{ .name = nm, .ty = fb.b.slotTy(vs) });
            if (named and !is_node_form) try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .slot = vs } });
            nf += 1;
            continue;
        }
        if (nf > 0) return error.InvalidForm;
        const is_last = i + 1 == nodes.len;
        last = try compileExpr(fb, cur, if (is_last) expected else null, is_last and tail, "");
    }
    if (is_node_form or nf > 0) {
        if (exp_node) |en| if (nf != types.get(en).fields.len) return error.TypeMismatch;
        const rty = exp_node orelse try types.intern(.node, fs.items, ty.UNIT);
        const dst = try fb.emitRt(.node_fix, rty, 0, @intCast(nf), rty, if (nf > 0) @intFromPtr(vals.items.ptr) else 0);
        if (tail) try fb.b.emitRet(dst);
        return .{ .s = if (tail) NONE else dst, .t = rty };
    }
    return if (nodes.len > 0) last else error.SyntaxError;
}

fn compileExpr(fb: *FnB, n: Node, expected: ?TypeId, tail: bool, bind_name: []const u8) CompileError!Res {
    fb.ctx.mark(n);
    const types = &fb.ctx.rt.types;
    const want_opt = if (expected) |e| types.get(e).kind == .opt else false;
    const inner_exp = if (want_opt) types.get(expected.?).inner else expected;
    const r: Res = switch (n.kind) {
        .int, .flt => blk: {
            const def_t = if (n.kind == .int) ty.I64 else ty.F64;
            const target = if (inner_exp) |e| (if (types.get(e).kind == (if (n.kind == .int) ty.Kind.int else ty.Kind.float)) e else def_t) else def_t;
            break :blk .{ .s = try fb.b.allocImm(target, try parseLitBits(types, n, target)), .t = target };
        },
        .str, .raw => .{ .s = try fb.emitBytes(ty.TEXT, try readTextLit(fb.arena(), n)), .t = ty.TEXT },
        .sym => .{ .s = try fb.b.allocImm(ty.SYMBOL, try fb.ctx.rt.internSymbol(n.text)), .t = ty.SYMBOL },
        .ident => blk: {
            if (std.mem.eql(u8, n.text, "nil")) {
                const nt = if (want_opt) expected.? else ty.UNIT;
                break :blk .{ .s = try fb.b.allocImm(nt, 0), .t = nt };
            }
            if (std.mem.eql(u8, n.text, "true") or std.mem.eql(u8, n.text, "false")) break :blk .{ .s = try fb.b.allocImm(ty.BOOL, @intFromBool(n.text[0] == 't')), .t = ty.BOOL };
            const v = (try fb.lookup(n.text)) orelse {
                fb.ctx.diag.set("unbound '{s}'", .{n.text});
                return error.UnboundIdentifier;
            };
            if (v.kind != .slot) return error.InvalidForm;
            break :blk .{ .s = v.kind.slot, .t = fb.b.slotTy(v.kind.slot) };
        },
        .list => try compileList(fb, n, expected, tail, bind_name),
    };
    if (r.t == ty.NEVER) return .{ .s = NONE, .t = expected orelse ty.NEVER };
    const e = expected orelse r.t;
    const out_s: u16 = if (r.t == e) r.s else if (types.get(e).kind == .opt and r.t == types.get(e).inner) blk: {
        if (r.s == NONE) return error.InvalidForm;
        if (!types.isBoxedOpt(e)) {
            const ns = try fb.b.allocSlot(e);
            try fb.b.emitMov(ns, r.s);
            break :blk ns;
        }
        break :blk try fb.emitRt(.opt_wrap, e, r.s, 0, e, 0);
    } else {
        fb.ctx.diag.setType(types, e, r.t);
        return error.TypeMismatch;
    };
    if (tail and out_s != NONE) try fb.b.emitRet(out_s);
    return .{ .s = if (tail) NONE else out_s, .t = e };
}

fn compileBinOperands(fb: *FnB, a_n: Node, b_n: Node, exp_a: ?TypeId) CompileError!struct { u16, u16 } {
    const types = &fb.ctx.rt.types;
    var par_out: [2]u16 = undefined;
    const exp_pair = if (exp_a) |e| [_]TypeId{ e, e } else null;
    if (try tryCompileParGroup(fb, &.{ a_n, b_n }, if (exp_pair) |*ep| ep else null, &par_out)) {
        if (fb.b.slotTy(par_out[0]) == fb.b.slotTy(par_out[1])) return .{ par_out[0], par_out[1] };
        fb.ctx.diag.setType(types, fb.b.slotTy(par_out[0]), fb.b.slotTy(par_out[1]));
        return error.TypeMismatch;
    }
    if (exp_a == null and (a_n.kind == .int or a_n.kind == .flt)) {
        const b = try fb.val(b_n, null);
        const bt = fb.b.slotTy(b);
        return .{ try fb.b.allocImm(bt, parseLitBits(types, a_n, bt) catch |e| {
            fb.ctx.diag.setType(types, if (a_n.kind == .int) ty.I64 else ty.F64, bt);
            return e;
        }), b };
    }
    const a = try fb.val(a_n, exp_a);
    const b = try fb.val(b_n, fb.b.slotTy(a));
    if (fb.b.slotTy(a) == fb.b.slotTy(b)) return .{ a, b };
    fb.ctx.diag.setType(types, fb.b.slotTy(a), fb.b.slotTy(b));
    return error.TypeMismatch;
}
fn compileCallArgs(fb: *FnB, arg_nodes: []const Node, param_tys: []const TypeId, out: *[MAX_ARITY]u16) CompileError!usize {
    if (arg_nodes.len != param_tys.len) {
        if (arg_nodes.len > param_tys.len) fb.ctx.mark(arg_nodes[param_tys.len]);
        fb.ctx.diag.set("expected {d} args, got {d}", .{ param_tys.len, arg_nodes.len });
        return error.ArityMismatch;
    }
    if (arg_nodes.len >= 2 and arg_nodes.len <= 8 and try tryCompileParGroup(fb, arg_nodes, param_tys, out[0..arg_nodes.len])) return arg_nodes.len;
    for (arg_nodes, param_tys, 0..) |an, pt, i| out[i] = try fb.val(an, pt);
    return arg_nodes.len;
}
fn emitCmpBr(fb: *FnB, op: emit.Op, a: u16, b: u16) CompileError!usize {
    return if (fb.b.isFastCmp(op, fb.b.slotTy(a))) fb.b.emitFastCmpBr(op, a, b) else fb.b.emitBrFalse(try fb.emitRt(.bin, ty.BOOL, a, b, @backingInt(op), 0));
}
fn resolveImportSrc(fb: *FnB, sp: []const u8, nm: []const u8) CompileError![]const u8 {
    if (fb.ctx.opts.pinned_imports) |pi| {
        for (pi) |imp| if (std.mem.eql(u8, imp.space, sp) and std.mem.eql(u8, imp.name, nm)) return imp.src;
        return error.UnboundIdentifier;
    }
    for (fb.ctx.imports.items) |imp| if (std.mem.eql(u8, imp.space, sp) and std.mem.eql(u8, imp.name, nm)) return imp.src;
    const r = fb.ctx.rt.src_resolver orelse return error.UnboundIdentifier;
    const msrc = r(fb.ctx.rt.src_ctx.?, sp, nm, fb.ctx.opts.grants, fb.arena()) orelse return error.UnboundIdentifier;
    try fb.ctx.imports.append(fb.arena(), .{ .space = try fb.arena().dupe(u8, sp), .name = try fb.arena().dupe(u8, nm), .src = try fb.arena().dupe(u8, msrc) });
    return msrc;
}
fn compileHostTree(fb: *FnB, prefix: []const u8) CompileError!Res {
    const rt = fb.ctx.rt;
    var kids: std.ArrayList([]const u8) = .empty;
    var any_matched = false;
    for (rt.hosts.items, 0..) |h, i| {
        if (prefix.len > 0 and std.mem.eql(u8, h.name, prefix)) {
            if (!elu.hasGrant(fb.ctx.opts.grants, i)) {
                fb.ctx.diag.set("host authority '{s}' denied", .{prefix});
                return error.AuthorityDenied;
            }
            return .{ .s = try fb.b.allocImm(h.sig, elu.HOST_BIT | @as(u64, @intCast(i))), .t = h.sig };
        }
        const rest = if (prefix.len == 0) h.name else if (h.name.len > prefix.len and std.mem.startsWith(u8, h.name, prefix) and h.name[prefix.len] == '/') h.name[prefix.len + 1 ..] else continue;
        any_matched = true;
        if (!elu.hasGrant(fb.ctx.opts.grants, i)) continue;
        const seg = if (std.mem.indexOfScalar(u8, rest, '/')) |sl| rest[0..sl] else rest;
        const dup = for (kids.items) |k| {
            if (std.mem.eql(u8, k, seg)) break true;
        } else false;
        if (!dup) try kids.append(fb.arena(), seg);
    }
    if (!any_matched) {
        fb.ctx.diag.set("unknown host '{s}'", .{prefix});
        return error.UnboundIdentifier;
    }
    if (kids.items.len == 0) {
        fb.ctx.diag.set("host authority '{s}' denied", .{prefix});
        return error.AuthorityDenied;
    }
    const fs = try fb.arena().alloc(ty.Field, kids.items.len);
    const vals = try fb.arena().alloc(u16, kids.items.len);
    for (kids.items, 0..) |seg, ki| {
        const cr = try compileHostTree(fb, if (prefix.len == 0) seg else try std.fmt.allocPrint(fb.arena(), "{s}/{s}", .{ prefix, seg }));
        fs[ki] = .{ .name = seg, .ty = cr.t };
        vals[ki] = cr.s;
    }
    const nty = try rt.types.intern(.node, fs, ty.UNIT);
    return .{ .s = try fb.emitRt(.node_fix, nty, 0, @intCast(vals.len), nty, @intFromPtr(vals.ptr)), .t = nty };
}

fn compileList(fb: *FnB, node: Node, expected: ?TypeId, tail: bool, bind_name: []const u8) CompileError!Res {
    const types = &fb.ctx.rt.types;
    if (fb.ctx.depth >= MAX_COMPILE_DEPTH) return error.SyntaxError;
    fb.ctx.depth += 1;
    defer fb.ctx.depth -= 1;
    const items = node.items;
    if (items.len == 0) return error.SyntaxError;
    if (items[0].kind == .ident) {
        const name = items[0].text;
        if (bin_ops.get(name)) |op| {
            const is_cmp = @backingInt(op) >= @backingInt(emit.Op.eq);
            if (items.len != 3 and (is_cmp or items.len != 4)) return error.SyntaxError;
            const ab = try compileBinOperands(fb, items[1], items[2], if (!is_cmp and expected != null and (types.isNumeric(expected.?) or types.isVec(expected.?))) expected else null);
            const at = fb.b.slotTy(ab[0]);
            if (items.len == 4) {
                if (!types.isVec(at) or @backingInt(op) > @backingInt(emit.Op.div)) return error.TypeMismatch;
                const ed = types.get(types.get(at).inner);
                if (!((ed.kind == .float or ed.kind == .int) and (ed.bits == 32 or ed.bits == 64))) return error.TypeMismatch;
                return .{ .s = try fb.emitRt(.vector, at, ab[0], ab[1], try fb.val(items[3], at), @backingInt(op)), .t = at };
            }
            const ad = types.get(at);
            if ((!is_cmp and !types.isNumeric(at)) or (ad.kind == .float and @backingInt(op) >= @backingInt(emit.Op.band) and !is_cmp) or (is_cmp and op != .eq and !types.isNumeric(at))) return error.TypeMismatch;
            const fast = fb.b.isFastCmp(op, at);
            if (is_cmp and fast) return .{ .s = try fb.b.emitCmp(op, ab[0], ab[1]), .t = ty.BOOL };
            if (fast and @backingInt(op) <= @backingInt(emit.Op.bxor) and (op != .div or at == ty.F64)) return .{ .s = try fb.b.emitBin(op, at, ab[0], ab[1]), .t = at };
            const rty = if (is_cmp) ty.BOOL else at;
            return .{ .s = try fb.emitRt(.bin, rty, ab[0], ab[1], @backingInt(op), 0), .t = rty };
        }
        if (std.meta.stringToEnum(Prim, name)) |p| {
            const args = items[1..];
            return switch (p) {
                .lambda => compileLambda(fb, node, bind_name),
                .@"if" => compileIfWhen(fb, args, expected, tail, true),
                .when => compileIfWhen(fb, args, expected, tail, false),
                .cond => compileMultiArm(fb, args, expected, tail, false),
                .case => compileMultiArm(fb, args, expected, tail, true),
                .let, .type => blk: {
                    if (args.len != 2) return error.SyntaxError;
                    if (p == .let and args[0].kind == .list) {
                        const obj = try fb.val(args[1], null);
                        const ot = fb.b.slotTy(obj);
                        if (!types.isRecord(ot)) return error.TypeMismatch;
                        for (args[0].items) |kn| {
                            const nm = (try fb.ctx.expectKind(kn, .sym)).text;
                            const fi = types.fieldIndex(ot, nm) orelse return error.InvalidForm;
                            try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .slot = try fb.b.emitFieldGet(obj, @intCast(fi), types.get(ot).fields[fi].ty) } });
                        }
                    } else {
                        const nm = (try fb.ctx.expectKind(args[0], .ident)).text;
                        if (p == .type) try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .type_val = try parseType(fb, args[1]) } }) else {
                            const r = try compileExpr(fb, args[1], null, false, nm);
                            if (r.s == NONE) return error.InvalidForm;
                            try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .slot = r.s }, .pure_fn = if (r.fn_meta) |f| !f.has_effect else false, .fn_mut = if (r.fn_meta) |f| f.mut_mask else 0 });
                        }
                    }
                    break :blk .{ .s = if (tail) try fb.b.allocImm(ty.UNIT, 0) else NONE, .t = ty.UNIT };
                },
                .import => blk: {
                    if (args.len < 1) return error.SyntaxError;
                    const sp = (try fb.ctx.expectKind(args[0], .sym)).text;
                    if (std.mem.eql(u8, sp, "host")) {
                        var path: std.ArrayList(u8) = .empty;
                        for (args[1..]) |seg_n| {
                            if (path.items.len > 0) try path.append(fb.arena(), '/');
                            try path.appendSlice(fb.arena(), (try fb.ctx.expectKind(seg_n, .sym)).text);
                        }
                        break :blk try compileHostTree(fb, path.items);
                    }
                    if (args.len != 2) return error.SyntaxError;
                    const nm = if (std.mem.eql(u8, sp, "file")) try readTextLit(fb.arena(), args[1]) else (try fb.ctx.expectKind(args[1], .sym)).text;
                    const entry = for (fb.ctx.mods.items) |me| {
                        if (std.mem.eql(u8, me.space, sp) and std.mem.eql(u8, me.name, nm)) break me;
                    } else mblk: {
                        const msrc = try resolveImportSrc(fb, sp, nm);
                        var obuf: [256]u8 = undefined;
                        const mod_origin = std.fmt.bufPrint(&obuf, "{s}/{s}", .{ sp, nm }) catch nm;
                        const prev = .{ fb.ctx.origin, fb.ctx.cur_src, fb.ctx.last_node };
                        fb.ctx.origin = mod_origin;
                        fb.ctx.cur_src = msrc;
                        defer {
                            fb.ctx.origin = prev[0];
                            fb.ctx.cur_src = prev[1];
                            fb.ctx.last_node = prev[2];
                        }
                        var m_ast = std.heap.ArenaAllocator.init(fb.ctx.alloc);
                        defer m_ast.deinit();
                        var mp: Parser = .{ .alloc = m_ast.allocator(), .src = msrc };
                        const mnodes = mp.parseList(false) catch |e| {
                            if (fb.ctx.diag.line == 0) captureErr(msrc, mp.err_off, mp.err_len, fb.ctx.diag, mod_origin);
                            return e;
                        };
                        errdefer if (fb.ctx.diag.line == 0) captureErr(msrc, fb.ctx.last_node.off, fb.ctx.last_node.len, fb.ctx.diag, mod_origin);
                        var mfb: FnB = .{ .ctx = fb.ctx, .b = emit.Builder.init(fb.ctx.alloc, fb.arena(), types) };
                        defer mfb.b.deinit();
                        try mfb.b.begin(0);
                        const mr = try compileNodeBody(&mfb, mnodes, true, null, true, false);
                        const me: ModEntry = .{ .space = try fb.arena().dupe(u8, sp), .name = try fb.arena().dupe(u8, nm), .f = try mfb.finalize(mr.t, msrc), .rty = mr.t };
                        try fb.ctx.mods.append(fb.arena(), me);
                        break :mblk me;
                    };
                    const cl = try fb.emitRt(.closure, entry.f.sig, 0, 0, @intFromPtr(entry.f), 0);
                    break :blk .{ .s = try fb.emitRt(.call, entry.rty, cl, 0, 0, 0), .t = entry.rty };
                },
                .cast, .bits => blk: {
                    if (args.len != 2) return error.SyntaxError;
                    const v = try fb.val(args[0], null);
                    const dt = try parseType(fb, args[1]);
                    const st = fb.b.slotTy(v);
                    if (p == .bits and (!types.isNumeric(st) or !types.isNumeric(dt) or types.bitWidth(st) != types.bitWidth(dt))) return error.TypeMismatch;
                    break :blk .{ .s = try fb.emitRt(.cast, dt, v, @intFromBool(p == .bits), dt, 0), .t = dt };
                },
                .vec => blk: {
                    if (args.len != 3) return error.SyntaxError;
                    const n = try fb.val(args[0], ty.U64);
                    const elem = try parseType(fb, args[2]);
                    const dt = try types.internNode(elem);
                    const dst = try fb.emitRt(.node_dyn, dt, n, try fb.val(args[1], elem), dt, 0);
                    try fb.fresh_vecs.append(fb.arena(), dst);
                    break :blk .{ .s = dst, .t = dt };
                },
                .node => blk: {
                    const sv = fb.vars.items.len;
                    defer fb.vars.items.len = sv;
                    break :blk try compileNodeBody(fb, args, false, expected, false, true);
                },
                .put => blk: {
                    if (args.len < 3) return error.ArityMismatch;
                    var obj = try fb.val(args[0], null);
                    for (args[1 .. args.len - 2]) |kn| obj = (try stepGet(fb, obj, kn)).s;
                    const kn = args[args.len - 2];
                    const vn = args[args.len - 1];
                    const ot = fb.b.slotTy(obj);
                    const od = types.get(ot);
                    fb.noteWrite(obj);
                    if (types.isVec(ot)) break :blk .{ .s = try fb.emitRt(.set, ot, obj, try fb.val(vn, od.inner), try fb.val(kn, ty.U64), 0), .t = ot };
                    const fi = try resolveFieldKey(types, ot, kn);
                    break :blk .{ .s = try fb.b.emitFieldSet(obj, fi, try fb.val(vn, od.fields[fi].ty)), .t = ot };
                },
                .clone => blk: {
                    if (args.len != 1) return error.SyntaxError;
                    const v = try fb.val(args[0], expected);
                    const vt = fb.b.slotTy(v);
                    break :blk .{ .s = try fb.emitRt(.clone, vt, v, 0, 0, 0), .t = vt };
                },
                .len => blk: {
                    if (args.len != 1) return error.SyntaxError;
                    const obj = try fb.val(args[0], null);
                    if (fb.b.slotTy(obj) != ty.TEXT and !types.isVec(fb.b.slotTy(obj))) return error.TypeMismatch;
                    break :blk .{ .s = try fb.b.emitLen(obj), .t = ty.U64 };
                },
                .view => blk: {
                    if (args.len != 1) return error.SyntaxError;
                    const a = try fb.val(args[0], null);
                    const dt = try types.internNode(ty.U8);
                    break :blk .{ .s = try fb.emitRt(.view, dt, a, 0, fb.b.slotTy(a), dt), .t = dt };
                },
                .restore => blk: {
                    if (args.len < 1 or args.len > 2) return error.SyntaxError;
                    const a = try fb.val(args[0], try types.internNode(ty.U8));
                    const dt = if (args.len == 2) try parseType(fb, args[1]) else (expected orelse ty.ANY);
                    break :blk .{ .s = try fb.emitRt(.restore, dt, a, 0, dt, 0), .t = dt };
                },
                .copy => blk: {
                    if (args.len != 5) return error.SyntaxError;
                    const av = try fb.arena().alloc(u16, 5);
                    av[0] = try fb.val(args[0], null);
                    const dt = fb.b.slotTy(av[0]);
                    if (!types.isVec(dt)) return error.TypeMismatch;
                    fb.noteWrite(av[0]);
                    for ([_]TypeId{ ty.U64, dt, ty.U64, ty.U64 }, 1..) |et, i| av[i] = try fb.val(args[i], et);
                    break :blk .{ .s = try fb.emitRt(.copy, dt, 0, 0, @intFromPtr(av.ptr), 0), .t = dt };
                },
                .spawn => blk: {
                    if (args.len != 4) return error.SyntaxError;
                    const av = try fb.arena().alloc(u16, 4);
                    for ([_]?TypeId{ ty.TEXT, null, ty.U64, ty.U64 }, 0..) |et, i| av[i] = try fb.val(args[i], et);
                    const et = fb.b.slotTy(av[1]);
                    if (et != ty.UNIT and !types.isRecord(et)) return error.TypeMismatch;
                    break :blk .{ .s = try fb.emitRt(.spawn, ty.HANDLE, 0, 0, @intFromPtr(av.ptr), 0), .t = ty.HANDLE };
                },
                .step => blk: {
                    if (args.len != 2) return error.SyntaxError;
                    const ch = try fb.val(args[0], ty.HANDLE);
                    const q = try fb.val(args[1], ty.U64);
                    const rty = try types.intern(.node, &.{ .{ .name = "status", .ty = ty.SYMBOL }, .{ .name = "val", .ty = ty.ANY } }, ty.UNIT);
                    break :blk .{ .s = try fb.emitRt(.step, rty, ch, q, rty, 0), .t = rty };
                },
                .fail => blk: {
                    if (args.len > 1) return error.SyntaxError;
                    try fb.b.emitRtCall(@intFromPtr(&elu.rtOp), elu.packOp(.fail, 0, if (args.len == 1) try fb.val(args[0], ty.SYMBOL) else NONE, 0), 0, 0, 1, false, std.math.maxInt(u32));
                    break :blk .{ .s = NONE, .t = ty.NEVER };
                },
            };
        }
        if (tail and fb.self_name.len > 0 and std.mem.eql(u8, name, fb.self_name)) {
            var ptys: [MAX_ARITY]TypeId = undefined;
            var args: [MAX_ARITY]u16 = undefined;
            for (0..fb.nparams) |pi| ptys[pi] = fb.b.slots.items[pi].ty;
            try fb.b.emitTailSelf(args[0..try compileCallArgs(fb, items[1..], ptys[0..fb.nparams], &args)]);
            return .{ .s = NONE, .t = fb.ret_ty };
        }
    }
    const callee = try fb.val(items[0], null);
    const ct0 = fb.b.slotTy(callee);
    const cd = types.get(ct0);
    if (cd.kind != .fn_type) {
        if (items.len < 2) return error.TypeMismatch;
        var cur: Res = .{ .s = callee, .t = ct0 };
        for (items[1..]) |kn| cur = try stepGet(fb, cur.s, kn);
        return cur;
    }
    var ptys: [MAX_ARITY]TypeId = undefined;
    var args: [MAX_ARITY]u16 = undefined;
    for (cd.fields, 0..) |f, fi| ptys[fi] = f.ty;
    const na = try compileCallArgs(fb, items[1..], ptys[0..cd.fields.len], &args);
    noteCalleeEffects(fb, items[0], args[0..na]);
    const ap = if (na > 0) @intFromPtr((try fb.arena().dupe(u16, args[0..na])).ptr) else 0;
    const do_tail = tail and (expected == null or expected.? == cd.inner);
    const dst = try fb.emitRt(.call, cd.inner, callee, @intCast(na), ap, @intFromBool(do_tail));
    return .{ .s = if (do_tail) NONE else dst, .t = cd.inner };
}

fn resolveFieldKey(types: *const ty.Table, ot: TypeId, kn: Node) CompileError!u16 {
    if (!types.isRecord(ot)) return error.TypeMismatch;
    const fi = if (kn.kind == .sym) (types.fieldIndex(ot, kn.text) orelse return error.InvalidForm) else if (kn.kind == .int) (std.fmt.parseInt(usize, kn.text, 10) catch return error.InvalidForm) else return error.InvalidForm;
    return if (fi < types.get(ot).fields.len) @intCast(fi) else error.InvalidForm;
}
fn stepGet(fb: *FnB, obj: u16, kn: Node) CompileError!Res {
    fb.ctx.mark(kn);
    const types = &fb.ctx.rt.types;
    const ot = fb.b.slotTy(obj);
    const od = types.get(ot);
    if (ot == ty.TEXT or types.isVec(ot)) {
        const et = if (ot == ty.TEXT) ty.U8 else od.inner;
        return .{ .s = try fb.emitRt(.get, et, obj, try fb.val(kn, ty.U64), 0, 0), .t = et };
    }
    const fi = try resolveFieldKey(types, ot, kn);
    return .{ .s = try fb.b.emitFieldGet(obj, fi, od.fields[fi].ty), .t = od.fields[fi].ty };
}
fn compileLambda(fb: *FnB, node: Node, sname: []const u8) CompileError!Res {
    const items = node.items;
    if (items.len < 4 or items[1].kind != .list or (items[1].items.len & 1) != 0) return error.SyntaxError;
    var child: FnB = .{ .ctx = fb.ctx, .parent = fb, .self_name = sname, .src_line = lineAt(fb.ctx.cur_src, node.off), .b = emit.Builder.init(fb.ctx.alloc, fb.arena(), &fb.ctx.rt.types) };
    defer child.b.deinit();
    var pi: usize = 0;
    while (pi < items[1].items.len) : (pi += 2) {
        if (child.nparams >= MAX_ARITY) return error.ArityMismatch;
        try child.vars.append(child.arena(), .{ .name = (try fb.ctx.expectKind(items[1].items[pi], .ident)).text, .kind = .{ .slot = try child.b.allocSlot(try parseType(&child, items[1].items[pi + 1])) } });
        child.nparams += 1;
    }
    child.ret_ty = try parseType(&child, items[items.len - 1]);
    try child.b.begin(child.nparams);
    const body = items[2 .. items.len - 1];
    child.has_effect = bodyHasHardEffect(body);
    for (body, 0..) |bn, i| _ = try compileExpr(&child, bn, if (i + 1 == body.len) child.ret_ty else null, i + 1 == body.len, "");
    const f = try child.finalize(child.ret_ty, fb.ctx.cur_src[node.off..node.end_off]);
    const cp = if (child.caps.items.len > 0) @intFromPtr((try fb.arena().dupe(u16, child.caps.items)).ptr) else 0;
    return .{ .s = try fb.emitRt(.closure, f.sig, 0, @intCast(child.caps.items.len), @intFromPtr(f), cp), .t = f.sig, .fn_meta = f };
}

const CondJump = struct { br_off: usize = 0, bind_name: []const u8 = "", bind_opt: u16 = NONE, bind_inner: TypeId = ty.UNIT };
fn compileCond(fb: *FnB, n: Node) CompileError!CondJump {
    fb.ctx.mark(n);
    if (n.kind == .list and n.items.len == 3 and n.items[0].kind == .ident) {
        if (std.mem.eql(u8, n.items[0].text, "let")) {
            const opt = try fb.val(n.items[2], null);
            const od = fb.ctx.rt.types.get(fb.b.slotTy(opt));
            return if (od.kind == .opt) .{ .br_off = try fb.b.emitBrFalse(opt), .bind_name = (try fb.ctx.expectKind(n.items[1], .ident)).text, .bind_opt = opt, .bind_inner = od.inner } else error.TypeMismatch;
        }
        if (bin_ops.get(n.items[0].text)) |op| if (@backingInt(op) >= @backingInt(emit.Op.eq)) {
            const ab = try compileBinOperands(fb, n.items[1], n.items[2], null);
            if (op != .eq and !fb.ctx.rt.types.isNumeric(fb.b.slotTy(ab[0]))) return error.TypeMismatch;
            return .{ .br_off = try emitCmpBr(fb, op, ab[0], ab[1]) };
        };
    }
    return .{ .br_off = try fb.b.emitBrFalse(try fb.val(n, ty.BOOL)) };
}

const Branch = struct {
    res_ty: ?TypeId,
    out: u16 = NONE,
    jumps: std.ArrayList(usize) = .empty,
    tail: bool,
    total: bool,
    fn runArm(self: *Branch, fb: *FnB, nodes: []const Node, cj: CondJump, seq: bool, is_last: bool) CompileError!void {
        const sv = fb.vars.items.len;
        defer fb.vars.items.len = sv;
        if (cj.bind_opt != NONE) {
            const val_s = try fb.b.allocSlot(cj.bind_inner);
            try fb.b.emitMov(val_s, if (!fb.ctx.rt.types.isBoxedOpt(fb.b.slotTy(cj.bind_opt))) cj.bind_opt else try fb.b.emitFieldGet(cj.bind_opt, 0, cj.bind_inner));
            try fb.vars.append(fb.arena(), .{ .name = cj.bind_name, .kind = .{ .slot = val_s } });
        }
        const exp = if (!self.total) (if (self.tail) ty.UNIT else null) else self.res_ty;
        const r = if (seq) try compileNodeBody(fb, nodes, false, exp, self.tail, false) else try compileExpr(fb, nodes[0], exp, self.tail, "");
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
    }
    fn endArm(self: *Branch, fb: *FnB, br_off: usize, post_cmp: u32) CompileError!void {
        if (!self.tail) {
            try fb.b.flushCost(0, .yield);
            try self.jumps.append(fb.arena(), try fb.b.emitJmp());
        }
        try fb.b.patchHere(br_off);
        fb.b.span_cost = post_cmp;
    }
    fn finish(self: *Branch, fb: *FnB) CompileError!Res {
        if (!self.total) {
            const nil_s = try fb.b.allocImm(ty.UNIT, 0);
            if (self.tail) try fb.b.emitRet(nil_s) else self.out = nil_s;
            self.res_ty = ty.UNIT;
        }
        for (self.jumps.items) |jp| try fb.b.patchHere(jp);
        return .{ .s = self.out, .t = self.res_ty orelse ty.NEVER };
    }
};
fn compileIfWhen(fb: *FnB, args: []const Node, expected: ?TypeId, tail: bool, comptime is_if: bool) CompileError!Res {
    if ((is_if and args.len != 3) or (!is_if and args.len < 2)) return error.SyntaxError;
    if (!is_if and expected != null and expected.? != ty.UNIT and expected.? != ty.NEVER) return error.TypeMismatch;
    const cj = try compileCond(fb, args[0]);
    const post_cmp = fb.b.span_cost;
    var br: Branch = .{ .res_ty = if (is_if) expected else ty.UNIT, .tail = tail, .total = is_if };
    try br.runArm(fb, if (is_if) args[1..2] else args[1..], cj, !is_if, false);
    try br.endArm(fb, cj.br_off, post_cmp);
    if (is_if) try br.runArm(fb, args[2..3], .{}, false, true);
    return br.finish(fb);
}
fn compileMultiArm(fb: *FnB, args: []const Node, expected: ?TypeId, tail: bool, comptime is_case: bool) CompileError!Res {
    const types = &fb.ctx.rt.types;
    if (is_case and args.len < 2) return error.SyntaxError;
    const sv: u16 = if (is_case) try fb.val(args[0], null) else NONE;
    const st: TypeId = if (is_case) fb.b.slotTy(sv) else ty.UNIT;
    const sd = types.get(st);
    if (is_case and sd.kind != .int and sd.kind != .bool and sd.kind != .symbol and sd.kind != .text) return error.TypeMismatch;
    const arms = if (is_case) args[1..] else args;
    if (arms.len == 0) return error.SyntaxError;
    var br: Branch = .{ .res_ty = expected, .tail = tail, .total = true };
    var seen_bits: std.ArrayList(u64) = .empty;
    var seen_strs: std.ArrayList([]const u8) = .empty;
    var exhaustive = false;
    for (arms, 0..) |arm, ai| {
        if (arm.kind != .list or arm.items.len < 2) return error.SyntaxError;
        const k = arm.items[0];
        if (k.kind == .ident and std.mem.eql(u8, k.text, "else")) {
            if (ai + 1 != arms.len) return error.SyntaxError;
            exhaustive = true;
            try br.runArm(fb, arm.items[1..], .{}, true, true);
            break;
        }
        var cj: CondJump = .{};
        var last_bool = false;
        if (is_case) {
            const ks: u16 = if (sd.kind == .text) blk: {
                const bs = try readTextLit(fb.arena(), k);
                for (seen_strs.items) |prev| if (std.mem.eql(u8, prev, bs)) return error.InvalidForm;
                try seen_strs.append(fb.arena(), bs);
                break :blk try fb.emitBytes(ty.TEXT, bs);
            } else blk: {
                const kb: u64 = switch (sd.kind) {
                    .int => if (k.kind == .int) try parseLitBits(types, k, st) else return error.TypeMismatch,
                    .bool => if (k.kind == .ident and std.mem.eql(u8, k.text, "true")) 1 else if (k.kind == .ident and std.mem.eql(u8, k.text, "false")) 0 else return error.TypeMismatch,
                    .symbol => if (k.kind == .sym) try fb.ctx.rt.internSymbol(k.text) else return error.TypeMismatch,
                    else => unreachable,
                };
                for (seen_bits.items) |prev| if (prev == kb) return error.InvalidForm;
                try seen_bits.append(fb.arena(), kb);
                break :blk try fb.b.allocImm(st, kb);
            };
            last_bool = sd.kind == .bool and seen_bits.items.len == 2;
            if (!last_bool) cj.br_off = try emitCmpBr(fb, .eq, sv, ks);
        } else cj = try compileCond(fb, k);
        const post_cmp = fb.b.span_cost;
        try br.runArm(fb, arm.items[1..], cj, true, last_bool);
        if (last_bool) exhaustive = true else try br.endArm(fb, cj.br_off, post_cmp);
    }
    br.total = exhaustive;
    if (!br.total and expected != null and expected.? != ty.UNIT and expected.? != ty.NEVER) return error.TypeMismatch;
    return br.finish(fb);
}

pub fn compile(rt: *elu.Runtime, alloc: std.mem.Allocator, src: []const u8, opts: CompileOpts) CompileError!*Fn {
    const diag = opts.diag orelse &rt.diag;
    diag.* = .{ .line = 0 };
    const mm = rt.mark();
    errdefer {
        rt.lockMeta();
        rt.rollback(mm);
        rt.unlockMeta();
    }
    const root_origin: []const u8 = if (opts.env == .graph) "<spawn>" else "<main>";
    var ast = std.heap.ArenaAllocator.init(alloc);
    defer ast.deinit();
    var parser: Parser = .{ .alloc = ast.allocator(), .src = src };
    const nodes = parser.parseList(false) catch |e| {
        if (diag.line == 0) captureErr(src, parser.err_off, parser.err_len, diag, root_origin);
        return e;
    };
    const unit = try emit.CodeUnit.create(rt, opts.max_bytes);
    errdefer unit.deinit();
    const ua = unit.arena.allocator();
    unit.root_src = try ua.dupe(u8, src);
    unit.expected = opts.expected;
    unit.has_ext_bindings = opts.env == .live;
    var ctx: CompCtx = .{ .rt = rt, .alloc = alloc, .unit = unit, .opts = opts, .diag = diag, .origin = root_origin, .cur_src = src };
    defer ctx.deinit();
    errdefer if (diag.line == 0) captureErr(ctx.cur_src, ctx.last_node.off, ctx.last_node.len, diag, ctx.origin);
    var fb: FnB = .{ .ctx = &ctx, .ret_ty = opts.expected orelse ty.UNIT, .b = emit.Builder.init(alloc, ua, &rt.types) };
    defer fb.b.deinit();
    var env_ty: ?TypeId = null;
    var env_slot: u16 = 0;
    switch (opts.env) {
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
                env_slot = try fb.emitRt(.restore, et, try fb.emitBytes(try rt.types.internNode(ty.U8), unit.env_graph), 0, et, 0);
                env_ty = et;
            }
        },
    }
    if (env_ty) |et| {
        if (!rt.types.isRecord(et)) return error.TypeMismatch;
        for (rt.types.get(et).fields, 0..) |ef, fi| try fb.vars.append(ua, .{ .name = ef.name, .kind = .{ .slot = try fb.b.emitFieldGet(env_slot, @intCast(fi), ef.ty) } });
    }
    const last = try compileNodeBody(&fb, nodes, true, opts.expected, true, false);
    unit.imports = if (opts.pinned_imports) |pi| blk: {
        const imps = try ua.alloc(emit.Import, pi.len);
        for (pi, 0..) |imp, i| imps[i] = .{ .space = try ua.dupe(u8, imp.space), .name = try ua.dupe(u8, imp.name), .src = try ua.dupe(u8, imp.src) };
        break :blk imps;
    } else ctx.imports.items;
    const f = try fb.finalize(opts.expected orelse last.t, src);
    try unit.seal(ctx.code_buf.items, ctx.pending.items);
    return f;
}
