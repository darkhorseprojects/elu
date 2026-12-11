const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const emit = @import("emit.zig");
const graph = @import("graph.zig");
const parse = @import("parse.zig");

const TypeId = ty.TypeId;
const Fn = emit.Fn;
const NONE = emit.NONE;
const MAX_ARITY = emit.MAX_ARITY;
const MAX_COMPILE_DEPTH = parse.MAX_COMPILE_DEPTH;
const NodeKind = parse.NodeKind;
const Node = parse.Node;

pub const CompileError = parse.CompileError;
pub const Env = union(enum) { none, graph: []const u8, live: TypeId };
pub const CompileOpts = struct {
    expected: ?TypeId = null,
    grants: elu.Grants = elu.ALL_GRANTS,
    env: Env = .none,
    pinned_imports: ?[]const emit.Import = null,
    max_bytes: usize = std.math.maxInt(usize),
    diag: ?*elu.Diag = null,
    origin: []const u8 = "<main>",
};

const TypeExport = struct { name: []const u8, ty: TypeId };
const Res = struct { s: u16, t: TypeId, fn_meta: ?*const Fn = null, mod_types: []const TypeExport = &.{} };
const bin_ops = std.StaticStringMap(emit.Op).initComptime(.{ .{ "+", .add }, .{ "-", .sub }, .{ "*", .mul }, .{ "/", .div }, .{ "%", .rem }, .{ "band", .band }, .{ "bor", .bor }, .{ "bxor", .bxor }, .{ "shl", .shl }, .{ "shr", .shr } });
const CmpSpec = struct { op: emit.Op = .eq, swap: bool = false, invert: bool = false };
const cmp_ops = std.StaticStringMap(CmpSpec).initComptime(.{ .{ "=", CmpSpec{} }, .{ "!=", CmpSpec{ .invert = true } }, .{ "<", CmpSpec{ .op = .lt } }, .{ "<=", CmpSpec{ .op = .le } }, .{ ">", CmpSpec{ .op = .lt, .swap = true } }, .{ ">=", CmpSpec{ .op = .le, .swap = true } } });
const prim_types = std.StaticStringMap(TypeId).initComptime(.{ .{ "void", ty.UNIT }, .{ "bool", ty.BOOL }, .{ "symbol", ty.SYMBOL }, .{ "bytes", ty.BYTES }, .{ "never", ty.NEVER }, .{ "any", ty.ANY }, .{ "f32", ty.F32 }, .{ "f64", ty.F64 }, .{ "handle", ty.HANDLE } });
const Prim = enum { let, type, lambda, @"if", match, @"try", import, cast, bits, list, repeat, node, put, len, copy, clone, spawn, step, view, restore, fail, @"and", @"or", not, join };
const Var = struct { name: []const u8, kind: union(enum) { slot: u16, type_val: TypeId }, pure_fn: bool = false, fn_mut: u32 = 0, mod_types: []const TypeExport = &.{} };
const ModEntry = struct { origin: []const u8, f: *emit.Fn, types: []const TypeExport = &.{} };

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
        try self.b.emitOp(tag, dst, a, x, bv, cv, (tag == .call and cv == 0) or tag == .step);
        return dst;
    }
    fn emitBytes(self: *FnB, dt: TypeId, bs: []const u8) !u16 {
        return self.emitRt(.bytes, dt, 0, @intCast(dt), @intFromPtr(bs.ptr), bs.len);
    }
    fn unwrapOpt(self: *FnB, opt_s: u16, inner: TypeId) !u16 {
        if (self.ctx.rt.types.isBoxedOpt(self.b.slotTy(opt_s))) return self.b.emitFieldGet(opt_s, 0, inner);
        const ns = try self.b.allocSlot(inner);
        try self.b.emitMov(ns, opt_s);
        return ns;
    }
    fn findVar(self: *const FnB, name: []const u8, mode: enum { local, up, type_up }) ?Var {
        var cur: ?*const FnB = self;
        while (cur) |f| : (cur = if (mode == .local) null else f.parent) {
            var i = f.vars.items.len;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, f.vars.items[i].name, name) and (mode != .type_up or f.vars.items[i].kind == .type_val)) return f.vars.items[i];
            }
        }
        return null;
    }
    fn lookup(self: *FnB, name: []const u8) !?Var {
        if (self.findVar(name, .local)) |v| return v;
        if (self.self_name.len > 0 and std.mem.eql(u8, self.self_name, name)) return .{ .name = name, .kind = .{ .slot = try self.emitRt(.load_self, try self.selfSig(self.ret_ty), 0, 0, 0, 0) } };
        if (self.parent) |par| if (try par.lookup(name)) |pv| {
            if (pv.kind == .type_val) return pv;
            const psl = par.b.slots.items[pv.kind.slot];
            if (psl.loc == .imm) return .{ .name = name, .kind = .{ .slot = try self.b.allocImm(psl.ty, psl.loc.imm) }, .mod_types = pv.mod_types };
            const ci: u16 = @intCast(std.mem.indexOfScalar(u16, self.caps.items, pv.kind.slot) orelse blk: {
                try self.caps.append(self.arena(), pv.kind.slot);
                break :blk self.caps.items.len - 1;
            });
            return .{ .name = name, .kind = .{ .slot = try self.emitRt(.load_cap, psl.ty, ci, 0, 0, 0) }, .pure_fn = pv.pure_fn, .fn_mut = pv.fn_mut, .mod_types = pv.mod_types };
        };
        return null;
    }
    fn finalize(self: *FnB, rty: TypeId) !*Fn {
        const cap_tys = try self.arena().alloc(TypeId, self.caps.items.len);
        if (self.parent) |par| for (self.caps.items, 0..) |cs, i| {
            cap_tys[i] = par.b.slots.items[cs].ty;
        };
        const fn_name = if (self.self_name.len > 0) self.self_name else if (self.parent == null) "<entry>" else "<lambda>";
        return self.b.finish(self.ctx.unit, &self.ctx.code_buf, &self.ctx.pending, .{ .sig = try self.selfSig(rty), .captures = cap_tys, .origin = self.ctx.origin, .name = fn_name, .src_line = self.src_line, .mut_mask = self.mut_mask, .has_effect = self.has_effect });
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
fn unwrapExpected(types: *const ty.Table, expected: ?TypeId) ?TypeId {
    const e = expected orelse return null;
    return if (types.get(e).kind == .opt) types.get(e).inner else e;
}
fn findTypeExport(ts: []const TypeExport, name: []const u8) ?TypeId {
    var i = ts.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, ts[i].name, name)) return ts[i].ty;
    }
    return null;
}
fn isPureCallee(fb: *const FnB, n: Node) bool {
    if (n.kind != .list or n.items.len == 0 or n.items[0].kind != .ident) return false;
    const nm = n.items[0].text;
    if (bin_ops.get(nm) != null or cmp_ops.get(nm) != null or std.meta.stringToEnum(Prim, nm) != null) return false;
    if (fb.self_name.len > 0 and std.mem.eql(u8, fb.self_name, nm)) return !fb.has_effect;
    return if (fb.findVar(nm, .up)) |v| v.pure_fn else false;
}
fn noteCalleeEffects(fb: *FnB, callee_n: Node, args: []const u16) void {
    if (callee_n.kind == .ident) {
        if (fb.self_name.len > 0 and std.mem.eql(u8, fb.self_name, callee_n.text)) return;
        if (fb.findVar(callee_n.text, .up)) |v| if (v.pure_fn) {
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
        const ct = if (fb.self_name.len > 0 and std.mem.eql(u8, fb.self_name, n.items[0].text)) try fb.selfSig(fb.ret_ty) else if (fb.findVar(n.items[0].text, .local)) |v| if (v.kind == .slot) fb.b.slotTy(v.kind.slot) else return false else return false;
        const cd = types.get(ct);
        if (cd.kind != .fn_type or n.items.len - 1 != cd.fields.len or (exps != null and exps.?[i] != cd.inner)) return false;
    }
    for (nodes, 0..) |n, i| {
        cs[i] = try fb.val(n.items[0], null);
        const cd = types.get(fb.b.slotTy(cs[i]));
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
    if (fb.findVar(name, .type_up)) |v| return v.kind.type_val;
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
    if (std.mem.eql(u8, h, "list")) return if (n.items.len == 2) types.internNode(try parseType(fb, n.items[1])) else error.InvalidType;
    if (n.items.len == 2 and n.items[1].kind == .sym) {
        if (fb.findVar(h, .up)) |v| if (findTypeExport(v.mod_types, n.items[1].text)) |tid| return tid;
    }
    if (std.mem.eql(u8, h, "union")) {
        var ufs: std.ArrayList(ty.Field) = .empty;
        var ui: usize = 1;
        while (ui < n.items.len) : (ui += 1) {
            const nm = (try fb.ctx.expectKind(n.items[ui], .sym)).text;
            ui += 1;
            if (ui >= n.items.len or nm.len == 0) return error.InvalidType;
            for (ufs.items) |prev| if (std.mem.eql(u8, prev.name, nm)) return error.InvalidType;
            try ufs.append(fb.arena(), .{ .name = nm, .ty = try parseType(fb, n.items[ui]) });
        }
        if (ufs.items.len == 0) return error.InvalidType;
        return types.intern(.@"union", ufs.items, ty.UNIT);
    }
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
fn tryParseType(fb: *FnB, n: Node) ?TypeId {
    if (n.kind == .list and n.items.len == 1 and n.items[0].kind == .ident and std.mem.eql(u8, n.items[0].text, "node")) return null;
    const prev_diag = fb.ctx.diag.*;
    const prev_node = fb.ctx.last_node;
    return parseType(fb, n) catch {
        fb.ctx.diag.* = prev_diag;
        fb.ctx.last_node = prev_node;
        return null;
    };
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
        if ((is_node_form or nf > 0 or i + 1 < nodes.len) and cur.kind == .list and cur.items.len > 0 and cur.items[0].kind == .ident and (std.mem.eql(u8, cur.items[0].text, "let") or std.mem.eql(u8, cur.items[0].text, "type"))) {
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
    const inner_exp = unwrapExpected(types, expected);
    const r: Res = switch (n.kind) {
        .int, .flt => blk: {
            const def_t = if (n.kind == .int) ty.I64 else ty.F64;
            const target = if (inner_exp) |e| (if (types.get(e).kind == (if (n.kind == .int) ty.Kind.int else ty.Kind.float)) e else def_t) else def_t;
            break :blk .{ .s = try fb.b.allocImm(target, try parse.parseLitBits(types, n, target)), .t = target };
        },
        .str, .raw => .{ .s = try fb.emitBytes(ty.BYTES, try parse.readTextLit(fb.arena(), n)), .t = ty.BYTES },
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
            break :blk .{ .s = v.kind.slot, .t = fb.b.slotTy(v.kind.slot), .mod_types = v.mod_types };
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
    return .{ .s = if (tail) NONE else out_s, .t = e, .fn_meta = r.fn_meta, .mod_types = r.mod_types };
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
        return .{ try fb.b.allocImm(bt, parse.parseLitBits(types, a_n, bt) catch |e| {
            fb.ctx.diag.setType(types, if (a_n.kind == .int) ty.I64 else ty.F64, bt);
            return e;
        }), b };
    }
    if (exp_a == null and a_n.kind == .ident and std.mem.eql(u8, a_n.text, "nil")) {
        const b = try fb.val(b_n, null);
        return .{ try fb.val(a_n, fb.b.slotTy(b)), b };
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
fn emitCmpBr(fb: *FnB, op: emit.Op, a: u16, b: u16, invert: bool) CompileError!usize {
    if (fb.b.isFastCmp(op, fb.b.slotTy(a))) return fb.b.emitFastCmpBr(op, a, b, invert);
    const s = try fb.emitRt(.bin, ty.BOOL, a, b, @backingInt(op), 0);
    return if (invert) fb.b.emitFastCmpBr(.eq, s, try fb.b.allocImm(ty.BOOL, 0), false) else fb.b.emitBrFalse(s);
}
fn resolveImportSrc(fb: *FnB, sp: []const u8, nm: []const u8) CompileError!elu.SourceRes {
    if (fb.ctx.opts.pinned_imports) |pi| {
        for (pi) |imp| if (std.mem.eql(u8, imp.space, sp) and std.mem.eql(u8, imp.name, nm)) return .{ .src = imp.src, .origin = try std.fmt.allocPrint(fb.arena(), "{s}/{s}", .{ sp, nm }) };
        return error.UnboundIdentifier;
    }
    const r = fb.ctx.rt.src_resolver orelse return error.UnboundIdentifier;
    const res = r(fb.ctx.rt.src_ctx.?, fb.ctx.origin, sp, nm, fb.ctx.opts.grants, fb.arena()) orelse return error.UnboundIdentifier;
    const dup = for (fb.ctx.imports.items) |imp| {
        if (std.mem.eql(u8, imp.space, sp) and std.mem.eql(u8, imp.name, nm)) break true;
    } else false;
    if (!dup) try fb.ctx.imports.append(fb.arena(), .{ .space = try fb.arena().dupe(u8, sp), .name = try fb.arena().dupe(u8, nm), .src = try fb.arena().dupe(u8, res.src) });
    return res;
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
        if (cmp_ops.get(name)) |c| {
            if (items.len != 3) return error.SyntaxError;
            const ab = try compileBinOperands(fb, if (c.swap) items[2] else items[1], if (c.swap) items[1] else items[2], null);
            const at = fb.b.slotTy(ab[0]);
            if (c.op != .eq and !types.isNumeric(at)) return error.TypeMismatch;
            const s = if (fb.b.isFastCmp(c.op, at)) try fb.b.emitCmp(c.op, ab[0], ab[1]) else try fb.emitRt(.bin, ty.BOOL, ab[0], ab[1], @backingInt(c.op), 0);
            return .{ .s = if (c.invert) try fb.b.emitCmp(.eq, s, try fb.b.allocImm(ty.BOOL, 0)) else s, .t = ty.BOOL };
        }
        if (bin_ops.get(name)) |op| {
            if (items.len != 3 and items.len != 4) return error.SyntaxError;
            const ab = try compileBinOperands(fb, items[1], items[2], if (expected != null and (types.isNumeric(expected.?) or types.isVec(expected.?))) expected else null);
            const at = fb.b.slotTy(ab[0]);
            if (items.len == 4) {
                if (!types.isVec(at) or @backingInt(op) > @backingInt(emit.Op.div)) return error.TypeMismatch;
                const ed = types.get(types.get(at).inner);
                if (!((ed.kind == .float or ed.kind == .int) and (ed.bits == 32 or ed.bits == 64))) return error.TypeMismatch;
                return .{ .s = try fb.emitRt(.vector, at, ab[0], ab[1], try fb.val(items[3], at), @backingInt(op)), .t = at };
            }
            if (!types.isNumeric(at) or (types.get(at).kind == .float and @backingInt(op) >= @backingInt(emit.Op.band))) return error.TypeMismatch;
            if (fb.b.isFastCmp(op, at) and @backingInt(op) <= @backingInt(emit.Op.bxor) and (op != .div or at == ty.F64)) return .{ .s = try fb.b.emitBin(op, at, ab[0], ab[1]), .t = at };
            return .{ .s = try fb.emitRt(.bin, at, ab[0], ab[1], @backingInt(op), 0), .t = at };
        }
        if (std.meta.stringToEnum(Prim, name)) |p| {
            const args = items[1..];
            return switch (p) {
                .lambda => compileLambda(fb, node, bind_name),
                .@"if" => compileIf(fb, args, expected, tail),
                .match => compileMatch(fb, args, expected, tail),
                .@"try" => compileTry(fb, args),
                .@"and" => compileLogic(fb, args, expected, true),
                .@"or" => compileLogic(fb, args, expected, false),
                .not => blk: {
                    if (args.len != 1) return error.SyntaxError;
                    const v = try fb.val(args[0], ty.BOOL);
                    break :blk .{ .s = try fb.b.emitCmp(.eq, v, try fb.b.allocImm(ty.BOOL, 0)), .t = ty.BOOL };
                },
                .join => blk: {
                    const exp_vec: ?TypeId = if (expected) |et| (if (types.isVec(et)) et else null) else null;
                    if (args.len == 0) {
                        const vt = exp_vec orelse ty.BYTES;
                        if (vt == ty.BYTES) break :blk .{ .s = try fb.emitBytes(ty.BYTES, ""), .t = ty.BYTES };
                        break :blk .{ .s = try fb.emitRt(.node_dyn, vt, 0, 0, 0, 0), .t = vt };
                    }
                    const first = try compileExpr(fb, args[0], exp_vec, false, "");
                    const vt = exp_vec orelse first.t;
                    if (!types.isVec(vt)) return error.TypeMismatch;
                    if (first.t != vt) return error.TypeMismatch;
                    const s0 = first.s;
                    if (args.len == 1) break :blk .{ .s = s0, .t = vt };
                    const ps = try fb.arena().alloc(u16, args.len);
                    ps[0] = s0;
                    for (args[1..], 1..) |an, i| ps[i] = try fb.val(an, vt);
                    break :blk .{ .s = try fb.emitRt(.join, vt, 0, @intCast(ps.len), @intFromPtr(ps.ptr), 0), .t = vt };
                },
                .let, .type => blk: {
                    if (args.len != 2) return error.SyntaxError;
                    if (p == .let and args[0].kind == .list) {
                        const rhs = try compileExpr(fb, args[1], null, false, "");
                        if (rhs.s == NONE) return error.InvalidForm;
                        const ot = fb.b.slotTy(rhs.s);
                        if (!types.isRecord(ot)) return error.TypeMismatch;
                        for (args[0].items) |kn| {
                            const nm = (try fb.ctx.expectKind(kn, .sym)).text;
                            if (types.fieldIndex(ot, nm)) |fi| {
                                try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .slot = try fb.b.emitFieldGet(rhs.s, @intCast(fi), types.get(ot).fields[fi].ty) } });
                            } else if (findTypeExport(rhs.mod_types, nm)) |tid| {
                                try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .type_val = tid } });
                            } else return error.InvalidForm;
                        }
                    } else {
                        const nm = (try fb.ctx.expectKind(args[0], .ident)).text;
                        if (p == .type) try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .type_val = try parseType(fb, args[1]) } }) else {
                            const r = try compileExpr(fb, args[1], null, false, nm);
                            if (r.s == NONE) return error.InvalidForm;
                            try fb.vars.append(fb.arena(), .{ .name = nm, .kind = .{ .slot = r.s }, .pure_fn = if (r.fn_meta) |f| !f.has_effect else false, .fn_mut = if (r.fn_meta) |f| f.mut_mask else 0, .mod_types = r.mod_types });
                        }
                    }
                    break :blk .{ .s = if (tail) try fb.b.allocImm(ty.UNIT, 0) else NONE, .t = ty.UNIT };
                },
                .import => blk: {
                    if (args.len < 1) return error.SyntaxError;
                    const sp0 = (try fb.ctx.expectKind(args[0], .sym)).text;
                    if (std.mem.eql(u8, sp0, "host")) {
                        var path: std.ArrayList(u8) = .empty;
                        for (args[1..]) |seg_n| {
                            if (path.items.len > 0) try path.append(fb.arena(), '/');
                            try path.appendSlice(fb.arena(), (try fb.ctx.expectKind(seg_n, .sym)).text);
                        }
                        break :blk try compileHostTree(fb, path.items);
                    }
                    if (args.len > 2) return error.SyntaxError;
                    const sp = if (args.len == 1) "pkg" else sp0;
                    const nm = if (args.len == 1) sp0 else if (std.mem.eql(u8, sp, "file")) try parse.readTextLit(fb.arena(), args[1]) else (try fb.ctx.expectKind(args[1], .sym)).text;
                    const res = try resolveImportSrc(fb, sp, nm);
                    const entry = for (fb.ctx.mods.items) |me| {
                        if (std.mem.eql(u8, me.origin, res.origin)) break me;
                    } else mblk: {
                        const prev = .{ fb.ctx.origin, fb.ctx.cur_src, fb.ctx.last_node };
                        fb.ctx.origin = res.origin;
                        fb.ctx.cur_src = res.src;
                        defer {
                            fb.ctx.origin = prev[0];
                            fb.ctx.cur_src = prev[1];
                            fb.ctx.last_node = prev[2];
                        }
                        var m_ast = std.heap.ArenaAllocator.init(fb.ctx.alloc);
                        defer m_ast.deinit();
                        var mp: parse.Parser = .{ .alloc = m_ast.allocator(), .src = res.src };
                        const mnodes = mp.parseList(false) catch |e| {
                            if (fb.ctx.diag.line == 0) parse.captureErr(res.src, mp.err_off, mp.err_len, fb.ctx.diag, res.origin);
                            return e;
                        };
                        errdefer if (fb.ctx.diag.line == 0) parse.captureErr(res.src, fb.ctx.last_node.off, fb.ctx.last_node.len, fb.ctx.diag, res.origin);
                        var mfb: FnB = .{ .ctx = fb.ctx, .b = emit.Builder.init(fb.ctx.alloc, fb.arena(), types) };
                        defer mfb.b.deinit();
                        try mfb.b.begin(0);
                        const mr = try compileNodeBody(&mfb, mnodes, true, null, true, false);
                        var texps: std.ArrayList(TypeExport) = .empty;
                        for (mfb.vars.items) |v| if (v.kind == .type_val) try texps.append(fb.arena(), .{ .name = try fb.arena().dupe(u8, v.name), .ty = v.kind.type_val });
                        const me: ModEntry = .{ .origin = try fb.arena().dupe(u8, res.origin), .f = try mfb.finalize(mr.t), .types = texps.items };
                        try fb.ctx.mods.append(fb.arena(), me);
                        break :mblk me;
                    };
                    const rty = types.get(entry.f.sig).inner;
                    const cl = try fb.emitRt(.closure, entry.f.sig, 0, 0, @intFromPtr(entry.f), 0);
                    break :blk .{ .s = try fb.emitRt(.call, rty, cl, 0, 0, 0), .t = rty, .mod_types = entry.types };
                },
                .cast, .bits => blk: {
                    if (args.len != 2) return error.SyntaxError;
                    const v = try fb.val(args[0], null);
                    const dt = try parseType(fb, args[1]);
                    const st = fb.b.slotTy(v);
                    if (p == .bits and (!types.isNumeric(st) or !types.isNumeric(dt) or types.bitWidth(st) != types.bitWidth(dt))) return error.TypeMismatch;
                    break :blk .{ .s = try fb.emitRt(.cast, dt, v, @intFromBool(p == .bits), dt, 0), .t = dt };
                },
                .repeat => blk: {
                    if (args.len != 2 and args.len != 3) return error.SyntaxError;
                    const n = try fb.val(args[0], ty.U64);
                    const exp_elem: ?TypeId = if (args.len == 3) try parseType(fb, args[2]) else if (unwrapExpected(types, expected)) |e| (if (types.isVec(e)) types.get(e).inner else null) else null;
                    const fill = try fb.val(args[1], exp_elem);
                    const elem = exp_elem orelse fb.b.slotTy(fill);
                    const dt = try types.internNode(elem);
                    const dst = try fb.emitRt(.node_dyn, dt, n, fill, dt, 0);
                    try fb.fresh_vecs.append(fb.arena(), dst);
                    break :blk .{ .s = dst, .t = dt };
                },
                .list => blk: {
                    const exp_elem: ?TypeId = if (unwrapExpected(types, expected)) |e| (if (types.isVec(e)) types.get(e).inner else null) else null;
                    const empty_elem: ?TypeId = if (args.len == 0) (exp_elem orelse return error.InvalidType) else if (args.len == 1) tryParseType(fb, args[0]) else null;
                    if (empty_elem) |elem| {
                        const dt = try types.internNode(elem);
                        const dst = try fb.emitRt(.node_dyn, dt, try fb.b.allocImm(ty.U64, 0), try fb.b.allocImm(elem, 0), dt, 0);
                        try fb.fresh_vecs.append(fb.arena(), dst);
                        break :blk .{ .s = dst, .t = dt };
                    }
                    const e0 = try fb.val(args[0], exp_elem);
                    const elem = exp_elem orelse fb.b.slotTy(e0);
                    const dt = try types.internNode(elem);
                    if (args.len == 1) {
                        const dst = try fb.emitRt(.node_dyn, dt, try fb.b.allocImm(ty.U64, 1), e0, dt, 0);
                        try fb.fresh_vecs.append(fb.arena(), dst);
                        break :blk .{ .s = dst, .t = dt };
                    }
                    const vals = try fb.arena().alloc(u16, args.len);
                    vals[0] = e0;
                    for (args[1..], 1..) |an, idx| vals[idx] = try fb.val(an, elem);
                    const dst = try fb.emitRt(.node_dyn, dt, try fb.b.allocImm(ty.U64, args.len), try fb.b.allocImm(elem, 0), dt, 0);
                    for (vals, 0..) |vs, idx| _ = try fb.emitRt(.set, dt, dst, vs, try fb.b.allocImm(ty.U64, idx), 0);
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
                    if (!types.isVec(fb.b.slotTy(obj))) return error.TypeMismatch;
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
                    for ([_]?TypeId{ ty.BYTES, null, ty.U64, ty.U64 }, 0..) |et, i| av[i] = try fb.val(args[i], et);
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
                    try fb.b.emitOp(.fail, 0, if (args.len == 1) try fb.val(args[0], ty.SYMBOL) else NONE, 0, 0, 0, false);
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
        if (fb.findVar(name, .type_up)) |tv| if (types.get(tv.kind.type_val).kind == .@"union") return compileUnionCtor(fb, tv.kind.type_val, items[1..]);
    }
    if (items[0].kind == .sym) {
        if (unwrapExpected(types, expected)) |uty| if (types.get(uty).kind == .@"union") return compileUnionCtor(fb, uty, items);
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
    if (types.isVec(ot)) {
        const et = od.inner;
        return .{ .s = try fb.emitRt(.get, et, obj, try fb.val(kn, ty.U64), 0, 0), .t = et };
    }
    const fi = try resolveFieldKey(types, ot, kn);
    return .{ .s = try fb.b.emitFieldGet(obj, fi, od.fields[fi].ty), .t = od.fields[fi].ty };
}
fn compileLambda(fb: *FnB, node: Node, sname: []const u8) CompileError!Res {
    const items = node.items;
    if (items.len < 4 or items[1].kind != .list or (items[1].items.len & 1) != 0) return error.SyntaxError;
    var child: FnB = .{ .ctx = fb.ctx, .parent = fb, .self_name = sname, .src_line = parse.lineAt(fb.ctx.cur_src, node.off), .b = emit.Builder.init(fb.ctx.alloc, fb.arena(), &fb.ctx.rt.types) };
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
    _ = try compileNodeBody(&child, body, false, child.ret_ty, true, false);
    const f = try child.finalize(child.ret_ty);
    const cp = if (child.caps.items.len > 0) @intFromPtr((try fb.arena().dupe(u16, child.caps.items)).ptr) else 0;
    return .{ .s = try fb.emitRt(.closure, f.sig, 0, @intCast(child.caps.items.len), @intFromPtr(f), cp), .t = f.sig, .fn_meta = f };
}

const ArmBind = struct { name: []const u8 = "", src: u16 = NONE, ty: TypeId = ty.UNIT, mode: enum { none, opt, union_pay } = .none };
const CondJump = struct { br_off: usize = 0, bind: ArmBind = .{} };
fn compileCond(fb: *FnB, n: Node) CompileError!CondJump {
    fb.ctx.mark(n);
    if (n.kind == .list and n.items.len == 3 and n.items[0].kind == .ident) {
        if (std.mem.eql(u8, n.items[0].text, "let")) {
            const opt = try fb.val(n.items[2], null);
            const od = fb.ctx.rt.types.get(fb.b.slotTy(opt));
            return if (od.kind == .opt) .{ .br_off = try fb.b.emitBrFalse(opt), .bind = .{ .name = (try fb.ctx.expectKind(n.items[1], .ident)).text, .src = opt, .ty = od.inner, .mode = .opt } } else error.TypeMismatch;
        }
        if (cmp_ops.get(n.items[0].text)) |c| {
            const ab = try compileBinOperands(fb, if (c.swap) n.items[2] else n.items[1], if (c.swap) n.items[1] else n.items[2], null);
            if (c.op != .eq and !fb.ctx.rt.types.isNumeric(fb.b.slotTy(ab[0]))) return error.TypeMismatch;
            return .{ .br_off = try emitCmpBr(fb, c.op, ab[0], ab[1], c.invert) };
        }
    }
    return .{ .br_off = try fb.b.emitBrFalse(try fb.val(n, ty.BOOL)) };
}

const Branch = struct {
    res_ty: ?TypeId,
    out: u16 = NONE,
    jumps: std.ArrayList(usize) = .empty,
    tail: bool,
    total: bool,
    fn runArm(self: *Branch, fb: *FnB, nodes: []const Node, bind: ArmBind, seq: bool, is_last: bool) CompileError!void {
        const sv = fb.vars.items.len;
        defer fb.vars.items.len = sv;
        if (bind.mode != .none) {
            const ps = if (bind.mode == .union_pay) try fb.b.emitFieldGet(bind.src, 0, bind.ty) else try fb.unwrapOpt(bind.src, bind.ty);
            try fb.vars.append(fb.arena(), .{ .name = bind.name, .kind = .{ .slot = ps } });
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

fn compileUnionCtor(fb: *FnB, uty: TypeId, items: []const Node) CompileError!Res {
    const types = &fb.ctx.rt.types;
    if (items.len < 1 or items.len > 2) return error.SyntaxError;
    const tag_nm = (try fb.ctx.expectKind(items[0], .sym)).text;
    const tag_idx = types.fieldIndex(uty, tag_nm) orelse return error.InvalidForm;
    const pt = types.get(uty).fields[tag_idx].ty;
    const pv: u16 = if (items.len == 1) blk: {
        if (pt != ty.UNIT) return error.ArityMismatch;
        break :blk try fb.b.allocImm(ty.UNIT, 0);
    } else try fb.val(items[1], pt);
    return .{ .s = try fb.emitRt(.opt_wrap, uty, pv, @intCast(tag_idx), uty, 0), .t = uty };
}

fn compileTry(fb: *FnB, args: []const Node) CompileError!Res {
    const types = &fb.ctx.rt.types;
    if (args.len < 1 or args.len > 2) return error.SyntaxError;
    const is_cmp = args[0].kind == .list and args[0].items.len == 3 and args[0].items[0].kind == .ident and cmp_ops.get(args[0].items[0].text) != null;
    var br_fail: usize = undefined;
    var out_s: u16 = NONE;
    var out_ty: TypeId = ty.BOOL;
    if (is_cmp) {
        br_fail = (try compileCond(fb, args[0])).br_off;
        out_s = try fb.b.allocImm(ty.BOOL, 1);
    } else {
        const v = try fb.val(args[0], null);
        const vt = fb.b.slotTy(v);
        const is_opt = types.get(vt).kind == .opt;
        if (!is_opt and vt != ty.BOOL) return error.TypeMismatch;
        br_fail = try fb.b.emitBrFalse(v);
        out_ty = if (is_opt) types.get(vt).inner else ty.BOOL;
        out_s = if (is_opt) try fb.unwrapOpt(v, out_ty) else v;
    }
    const post_cmp = fb.b.span_cost;
    try fb.b.flushCost(0, .yield);
    const jmp_ok = try fb.b.emitJmp();
    try fb.b.patchHere(br_fail);
    fb.b.span_cost = post_cmp;
    const fb_n: Node = if (args.len == 2) args[1] else .{ .kind = .ident, .text = "nil", .off = args[0].off, .len = args[0].len };
    const fr = try compileExpr(fb, fb_n, fb.ret_ty, true, "");
    if (fr.t != ty.NEVER and fr.t != fb.ret_ty) return error.TypeMismatch;
    try fb.b.patchHere(jmp_ok);
    fb.b.span_cost = post_cmp;
    return .{ .s = out_s, .t = out_ty };
}

fn compileLogic(fb: *FnB, args: []const Node, expected: ?TypeId, comptime is_and: bool) CompileError!Res {
    if (args.len < 2) return error.SyntaxError;
    const types = &fb.ctx.rt.types;
    // Check for optional defaulting: [or opt fallback...]
    if (!is_and) {
        const first = try fb.val(args[0], null);
        const ft = fb.b.slotTy(first);
        if (types.get(ft).kind == .opt) {
            const inner = types.get(ft).inner;
            const out_ty: TypeId = if (args.len > 2) ft else if (expected) |e| e else inner;
            const out = try fb.b.allocSlot(out_ty);
            const br_nil = try fb.b.emitBrFalse(first);
            const post_cmp = fb.b.span_cost;
            if (out_ty == ft) {
                try fb.b.emitMov(out, first);
            } else if (out_ty == inner) {
                try fb.b.emitMov(out, if (!types.isBoxedOpt(ft)) first else try fb.b.emitFieldGet(first, 0, inner));
            } else return error.TypeMismatch;
            try fb.b.flushCost(0, .yield);
            const jmp_end = try fb.b.emitJmp();
            try fb.b.patchHere(br_nil);
            fb.b.span_cost = post_cmp;
            const rest_s = if (args.len == 2) try fb.val(args[1], out_ty) else (try compileLogic(fb, args[1..], expected, false)).s;
            if (fb.b.slotTy(rest_s) != out_ty) return error.TypeMismatch;
            try fb.b.emitMov(out, rest_s);
            try fb.b.patchHere(jmp_end);
            return .{ .s = out, .t = out_ty };
        }
        if (ft != ty.BOOL) return error.TypeMismatch;
        const out = try fb.b.allocSlot(ty.BOOL);
        var jumps: std.ArrayList(usize) = .empty;
        for (0..args.len - 1) |i| {
            const v = if (i == 0) first else try fb.val(args[i], ty.BOOL);
            try fb.b.emitMov(out, v);
            const bf = try fb.b.emitBrFalse(v);
            try fb.b.flushCost(0, .yield);
            try jumps.append(fb.arena(), try fb.b.emitJmp());
            try fb.b.patchHere(bf);
        }
        try fb.b.emitMov(out, try fb.val(args[args.len - 1], ty.BOOL));
        for (jumps.items) |jp| try fb.b.patchHere(jp);
        return .{ .s = out, .t = ty.BOOL };
    }
    // is_and
    const out = try fb.b.allocSlot(ty.BOOL);
    var jumps: std.ArrayList(usize) = .empty;
    for (args[0 .. args.len - 1]) |an| {
        const v = try fb.val(an, ty.BOOL);
        try fb.b.emitMov(out, v);
        try jumps.append(fb.arena(), try fb.b.emitBrFalse(v));
    }
    try fb.b.emitMov(out, try fb.val(args[args.len - 1], ty.BOOL));
    for (jumps.items) |jp| try fb.b.patchHere(jp);
    return .{ .s = out, .t = ty.BOOL };
}

fn compileIf(fb: *FnB, args: []const Node, expected: ?TypeId, tail: bool) CompileError!Res {
    if (args.len < 3 or (args.len & 1) == 0) return error.SyntaxError;
    var br: Branch = .{ .res_ty = expected, .tail = tail, .total = true };
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 2) {
        const cj = try compileCond(fb, args[i]);
        const post_cmp = fb.b.span_cost;
        try br.runArm(fb, args[i + 1 .. i + 2], cj.bind, false, false);
        try br.endArm(fb, cj.br_off, post_cmp);
    }
    try br.runArm(fb, args[args.len - 1 .. args.len], .{}, false, true);
    return br.finish(fb);
}

fn compileMatch(fb: *FnB, args: []const Node, expected: ?TypeId, tail: bool) CompileError!Res {
    const types = &fb.ctx.rt.types;
    // [match scrutinee pat1 expr1 pat2 expr2 ... (else exprN)?]
    if (args.len < 3 or (args.len & 1) == 0) return error.SyntaxError;
    const sv = try fb.val(args[0], null);
    const st = fb.b.slotTy(sv);
    const sd = types.get(st);
    if (sd.kind != .@"union" and sd.kind != .opt and sd.kind != .int and sd.kind != .bool and sd.kind != .symbol and st != ty.BYTES) return error.TypeMismatch;

    const pairs = args[1..];
    const n_arms = pairs.len / 2;
    const last_pat = pairs[pairs.len - 2];
    const has_else = last_pat.kind == .ident and std.mem.eql(u8, last_pat.text, "else");

    // Pre-check exhaustiveness
    const exhaustive = has_else or
        (sd.kind == .bool and n_arms == 2) or
        (sd.kind == .opt and n_arms == 2) or
        (sd.kind == .@"union" and n_arms == sd.fields.len);
    if (!exhaustive and expected != null and expected.? != ty.UNIT and expected.? != ty.NEVER) return error.TypeMismatch;

    var br: Branch = .{ .res_ty = if (exhaustive) expected else ty.UNIT, .tail = tail, .total = exhaustive };
    const tag_slot: u16 = if (sd.kind == .@"union") try fb.b.emitLen(sv) else NONE;

    var seen_bits: std.ArrayList(u64) = .empty;
    var seen_strs: std.ArrayList([]const u8) = .empty;
    var seen_some = false;
    var seen_nil = false;

    var ai: usize = 0;
    while (ai < n_arms) : (ai += 1) {
        const pat = pairs[ai * 2];
        const body = pairs[ai * 2 + 1 .. ai * 2 + 2];
        if (pat.kind == .ident and std.mem.eql(u8, pat.text, "else")) {
            if (ai + 1 != n_arms) return error.SyntaxError;
            try br.runArm(fb, body, .{}, false, true);
            break;
        }
        var br_off: usize = 0;
        var last_arm = false;
        var bind: ArmBind = .{};

        if (sd.kind == .@"union") {
            if (pat.kind != .list or pat.items.len < 1 or pat.items.len > 2) return error.SyntaxError;
            const tnm = (try fb.ctx.expectKind(pat.items[0], .sym)).text;
            const ti = types.fieldIndex(st, tnm) orelse return error.InvalidForm;
            for (seen_bits.items) |prev| if (prev == ti) return error.InvalidForm;
            try seen_bits.append(fb.arena(), ti);
            if (pat.items.len == 2) {
                const bn = (try fb.ctx.expectKind(pat.items[1], .ident)).text;
                if (!std.mem.eql(u8, bn, "_")) bind = .{ .name = bn, .src = sv, .ty = sd.fields[ti].ty, .mode = .union_pay };
            }
            last_arm = seen_bits.items.len == sd.fields.len;
            if (!last_arm) br_off = try emitCmpBr(fb, .eq, tag_slot, try fb.b.allocImm(ty.U64, ti), false);
        } else if (sd.kind == .opt) {
            if (pat.kind == .ident and std.mem.eql(u8, pat.text, "nil")) {
                if (seen_nil) return error.InvalidForm;
                seen_nil = true;
                last_arm = seen_some and seen_nil;
                if (!last_arm) br_off = try emitCmpBr(fb, .eq, sv, try fb.b.allocImm(st, 0), false);
            } else if (pat.kind == .list and pat.items.len == 2 and pat.items[0].kind == .sym and std.mem.eql(u8, pat.items[0].text, "some")) {
                if (seen_some) return error.InvalidForm;
                seen_some = true;
                const bn = (try fb.ctx.expectKind(pat.items[1], .ident)).text;
                if (!std.mem.eql(u8, bn, "_")) bind = .{ .name = bn, .src = sv, .ty = sd.inner, .mode = .opt };
                last_arm = seen_some and seen_nil;
                if (!last_arm) br_off = try fb.b.emitBrFalse(sv);
            } else return error.SyntaxError;
        } else {
            const ks: u16 = if (st == ty.BYTES) blk: {
                const bs = try parse.readTextLit(fb.arena(), pat);
                for (seen_strs.items) |prev| if (std.mem.eql(u8, prev, bs)) return error.InvalidForm;
                try seen_strs.append(fb.arena(), bs);
                break :blk try fb.emitBytes(ty.BYTES, bs);
            } else blk: {
                const kb: u64 = switch (sd.kind) {
                    .int => if (pat.kind == .int) try parse.parseLitBits(types, pat, st) else return error.TypeMismatch,
                    .bool => if (pat.kind == .ident and std.mem.eql(u8, pat.text, "true")) 1 else if (pat.kind == .ident and std.mem.eql(u8, pat.text, "false")) 0 else return error.TypeMismatch,
                    .symbol => if (pat.kind == .sym) try fb.ctx.rt.internSymbol(pat.text) else return error.TypeMismatch,
                    else => unreachable,
                };
                for (seen_bits.items) |prev| if (prev == kb) return error.InvalidForm;
                try seen_bits.append(fb.arena(), kb);
                break :blk try fb.b.allocImm(st, kb);
            };
            last_arm = sd.kind == .bool and seen_bits.items.len == 2;
            if (!last_arm) br_off = try emitCmpBr(fb, .eq, sv, ks, false);
        }

        const post_cmp = fb.b.span_cost;
        try br.runArm(fb, body, bind, false, last_arm);
        if (!last_arm) try br.endArm(fb, br_off, post_cmp);
    }
    return br.finish(fb);
}

pub fn compile(rt: *elu.Runtime, alloc: std.mem.Allocator, src: []const u8, opts: CompileOpts) CompileError!*Fn {
    const diag = opts.diag orelse &rt.diag;
    diag.* = .{ .line = 0 };
    const mm = rt.mark();
    errdefer rt.rollbackLocked(mm);
    const root_origin: []const u8 = if (opts.env == .graph) "<spawn>" else opts.origin;
    var ast = std.heap.ArenaAllocator.init(alloc);
    defer ast.deinit();
    var parser: parse.Parser = .{ .alloc = ast.allocator(), .src = src };
    const nodes = parser.parseList(false) catch |e| {
        if (diag.line == 0) parse.captureErr(src, parser.err_off, parser.err_len, diag, root_origin);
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
    errdefer if (diag.line == 0) parse.captureErr(ctx.cur_src, ctx.last_node.off, ctx.last_node.len, diag, ctx.origin);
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
    const f = try fb.finalize(opts.expected orelse last.t);
    try unit.seal(ctx.code_buf.items, ctx.pending.items);
    return f;
}
