const std = @import("std");
const S = @import("syntax.zig");
const Emit = @import("codegen/emit.zig");
const R = @This();
const Str = []const u8;
const eq = std.mem.eql;
pub const Class = enum(u2) { none, gp, fp, obj };
pub const Type = enum(u16) {
    void,
    i64,
    f64,
    bool,
    u8,
    bytes,
    child,
    _,
    pub fn class(t: Type) Class {
        return switch (t) {
            .void => .none,
            .i64, .bool, .u8 => .gp,
            .f64 => .fp,
            else => .obj,
        };
    }
};
const Shape = struct { kind: enum { list, node, function }, fields: []const Type, result: Type = .void };
pub const Op = enum(u8) { entry, param, constant, literal, branch, jump, merge, loop, back, phi, select, ret, call, invoke, closure, capture, init_field, node, field, bytes, list, len, get, put, pop, removed, slice, join, yield, host, spawn, save, step, trap, u8, i64, f64, add, sub, mul, div, rem, band, bor, xor, shl, shr, lt, le, gt, ge, eq, ne };
const Flags = packed struct(u8) { class: Class = .none, checked: bool = true, fused: bool = false, skip: bool = false, unique: bool = false, raw: bool = false, hoist: bool = false };
pub const Args = [6]u16;
pub const Slot = extern struct {
    op: Op,
    flags: Flags = .{},
    reg: u16 = 0,
    args: Args = @splat(0),
    last_use: u16 = 0,
    aux: u16 = 0,
    pub fn bits(v: Slot) u64 {
        return @bitCast(v.args[0..4].*);
    }
    pub fn operands(v: Slot) Args {
        return switch (v.op) {
            .entry, .loop, .constant => @splat(0),
            else => v.args,
        };
    }
    pub fn ty(v: Slot) Type {
        return @fromBackingInt(v.reg);
    }
};
pub const Function = struct {
    start: u32,
    end: u32,
    sig: Type,
    names: [6]Str = undefined,
    offset: u32 = 0,
    captures: [8]Type = @splat(.void),
    test_name: ?Str = null,
};
const Module = struct {
    shapes: std.ArrayList(Shape) = .empty,
    funcs: std.ArrayList(Function) = .empty,
    names: std.StringHashMapUnmanaged(u16) = .empty,
    globals: std.StringHashMapUnmanaged(u32) = .empty,
    strings: std.ArrayList(Str) = .empty,
    main: ?u16 = null,
    step: Type = undefined,
};
const Local = struct { name: Str, id: u16 };
const Change = struct { index: usize, old: u16 };
gpa: std.mem.Allocator,
s: S,
m: *Module,
tape: std.ArrayList(Slot) = .empty,
locals: std.ArrayList(Local) = .empty,
undo: std.ArrayList(Change) = .empty,
parent: ?*R = null,
emitter: ?*Emit = null,
fid: u16 = 0,
captured: [8]u16 = @splat(0),

fn shape(r: *R, t: Type) Shape {
    return if (@backingInt(t) >= 7) r.m.shapes.items[@backingInt(t) - 7] else .{ .kind = .node, .fields = &.{} };
}
pub fn intern(r: *R, key: Shape) !Type {
    const pool = &r.m.shapes;
    for (pool.items, 7..) |v, k| if (v.kind == key.kind and v.result == key.result and eq(Type, v.fields, key.fields)) return @fromBackingInt(@intCast(k));
    if (pool.items.len >= 65528) return error.TooManyTypes;
    try pool.append(r.gpa, .{ .kind = key.kind, .result = key.result, .fields = try r.gpa.dupe(Type, key.fields) });
    return @fromBackingInt(@intCast(pool.items.len + 6));
}
fn typeAt(r: *R, i: u32, depth: u8) anyerror!?Type {
    if (depth == 64) return error.RecursiveType;
    const s = r.s;
    if (!s.list(i)) {
        const name = s.atom(i);
        if (std.meta.stringToEnum(Type, name)) |t| return t;
        const at = s.aliases.get(name) orelse return null;
        return r.typeAt(at, depth + 1);
    }
    const fun = s.form(i, "fn");
    const list = s.form(i, "list");
    if (!fun and !list and !s.form(i, "node")) return null;
    var j = i + 2;
    if (j >= s.next(i) or (fun and !s.list(j))) return null;
    const stop = if (fun) s.next(j) else s.next(i);
    if (fun) j += 1;
    var fields: [64]Type = undefined;
    var n: usize = 0;
    while (j < stop) : (j = s.next(j)) {
        if (!fun and !list and std.mem.startsWith(u8, s.atom(j), ":")) j += 1;
        if (j >= stop or n == 64) return error.InvalidType;
        fields[n] = (try r.typeAt(j, depth + 1)) orelse return null;
        if (fields[n] == .void) return error.InvalidType;
        n += 1;
    }
    if ((fun and (n > 6 or stop >= s.next(i) or s.next(stop) != s.next(i))) or (list and n != 1)) return null;
    const ret = if (fun) (try r.typeAt(stop, depth + 1)) orelse return null else Type.void;
    return try r.intern(.{ .kind = if (fun) .function else if (list) .list else .node, .fields = fields[0..n], .result = ret });
}
fn function(r: *R, i: u32) !u16 {
    const s = r.s;
    const p = i + 2;
    if (p >= s.next(i) or !s.list(p) or s.next(p) == s.next(i)) return error.InvalidFunction;
    var f: Function = .{ .start = s.next(p), .end = s.next(i), .sig = undefined };
    var params: [6]Type = undefined;
    var n: usize = 0;
    var j = p + 1;
    while (j < s.next(p)) {
        if (n == 6) return error.TooManyArguments;
        f.names[n] = try s.nameAt(j);
        j += 1;
        const t = if (j < s.next(p)) try r.typeAt(j, 0) else null;
        if (t == .void) return error.BadParameter;
        params[n] = t orelse .i64;
        if (t != null) j = s.next(j);
        n += 1;
    }
    j = f.start;
    while (s.next(j) < f.end) j = s.next(j);
    const ret = if (j > f.start) try r.typeAt(j, 0) else null;
    if (ret != null) f.end = j;
    f.sig = try r.intern(.{ .kind = .function, .fields = params[0..n], .result = ret orelse .i64 });
    return r.declare(f);
}
pub fn declare(r: *R, f: Function) !u16 {
    if (r.m.funcs.items.len >= 65535) return error.TooManyFunctions;
    try r.m.funcs.append(r.gpa, f);
    return @intCast(r.m.funcs.items.len - 1);
}
pub fn init(gpa: std.mem.Allocator, source: Str) !R {
    var r: R = .{ .gpa = gpa, .s = try S.parse(gpa, source), .m = try gpa.create(Module) };
    const m = r.m;
    m.* = .{};
    try r.s.declarations(gpa);
    const s = r.s;
    m.step = try r.intern(.{ .kind = .node, .fields = &.{ .i64, .i64, .i64 } });
    for (s.decls.items) |d| {
        if (d.kind != .value) continue;
        const i = d.body_idx;
        if (m.names.contains(d.name) or m.globals.contains(d.name)) return error.DuplicateName;
        if (s.form(i, "fn")) {
            const id = try r.function(i);
            try m.names.put(gpa, d.name, id);
            if (d.exported and eq(u8, d.name, "main")) {
                if (!r.entry(id)) return error.InvalidMain;
                m.main = id;
            }
        } else try m.globals.put(gpa, d.name, i);
    }
    return r;
}
pub fn entry(r: *R, id: u16) bool {
    const sig = r.shape(r.m.funcs.items[id].sig);
    return sig.fields.len == 0 and sig.result.class() != .obj and r.m.funcs.items[id].captures[0] == .void;
}
fn ty(r: *R, id: u16) Type {
    return r.tape.items[id].ty();
}
fn checkOp(r: *R, v: Slot) !Type {
    const bad = error.TypeMismatch;
    const x = v.operands();
    const a, const b, const c = .{ r.ty(x[0]), r.ty(x[1]), r.ty(x[2]) };
    const sa = r.shape(a);
    const sequence = a == .bytes or sa.kind == .list;
    const elem = if (sa.kind == .list) sa.fields[0] else Type.i64;
    const f = r.m.funcs.items[r.fid];
    const sig = r.shape(f.sig);
    const i = v.aux;
    const numeric = a == .i64 or a == .f64;
    return switch (v.op) {
        .constant => if (v.ty() == .i64 or v.ty() == .f64 or (v.ty() == .bool and v.bits() <= 1)) v.ty() else bad,
        .literal => if (i < r.m.strings.items.len and (v.ty() == .bytes or (r.shape(v.ty()).kind == .list and r.shape(v.ty()).fields[0] == .i64))) v.ty() else bad,
        .param => if (i < sig.fields.len) sig.fields[i] else bad,
        .capture => if (i < 8 and f.captures[i] != .void) f.captures[i] else bad,
        .closure => if (i < r.m.funcs.items.len) r.m.funcs.items[i].sig else bad,
        .init_field => if (sa.kind == .function and i < 8 and b != .void) a else bad,
        .call, .invoke, .node => blk: {
            var fields: [6]Type = undefined;
            var n: usize = 0;
            while (n < 6 and x[n] != 0) : (n += 1) fields[n] = r.ty(x[n]);
            if (v.op == .node) break :blk try r.intern(.{ .kind = .node, .fields = fields[0..n] });
            const callee = if (v.op == .invoke) r.shape(r.ty(i)) else if (i < r.m.funcs.items.len) r.shape(r.m.funcs.items[i].sig) else return error.BadCall;
            if (callee.kind != .function or !eq(Type, callee.fields, fields[0..n])) return error.BadCall;
            break :blk callee.result;
        },
        .field => if (sa.kind == .node and i < sa.fields.len) sa.fields[i] else error.BadSlot,
        .spawn => if ((a == .bytes and b == .void and i == 65535) or (a == .i64 and b == a and c == a and i < r.m.funcs.items.len and r.entry(i))) .child else bad,
        .save => if (a == .child) .bytes else bad,
        .step => if (a == .child and b == .i64 and c == .i64) r.m.step else bad,
        .yield => if (a.class() != .obj) .i64 else bad,
        .host => if (@import("host").valid(i, a, b, r.m.step)) .i64 else bad,
        .trap => .void,
        .bytes => if (a == .i64) .bytes else bad,
        .list => if ((a == .i64 or a == .void) and r.shape(v.ty()).kind == .list) v.ty() else bad,
        .get => if (sequence and b == .i64) elem else bad,
        .put => if (sequence and b == .i64 and c == elem) a else bad,
        .pop => if (sequence) a else bad,
        .removed => if (sequence and r.tape.items[x[0]].op == .pop) elem else bad,
        .slice => if (sequence and b == .i64 and c == .i64) a else bad,
        .join => if (sequence and b == a) a else bad,
        .len => if (sequence) .i64 else bad,
        .i64 => if (a == .bool or a == .u8 or a == .f64) .i64 else bad,
        .f64, .u8 => if (a != .i64) bad else if (v.op == .u8) .u8 else .f64,
        .add, .sub, .mul, .div => if (numeric and a == b) a else bad,
        .band, .bor, .xor, .shl, .shr, .rem => if (a == .i64 and b == a) a else bad,
        .eq, .ne, .lt, .le, .gt, .ge => if ((numeric or a == .bool) and a == b) .bool else bad,
        .ret => if (a == sig.result) .void else error.BadReturn,
        .branch => if (a == .bool) .void else error.BadCondition,
        .phi => if (a == b or x[1] == 0) a else bad,
        .select => if (a == .bool and b == c and b.class() == .gp) b else bad,
        else => .void,
    };
}
fn add(r: *R, op: Op, ids: []const u16, aux: u16, hint: Type) !u16 {
    const id: u16 = @intCast(r.tape.items.len);
    if (id == 65535) return error.FunctionTooLarge;
    var v: Slot = .{ .op = op, .aux = aux, .reg = @backingInt(hint) };
    @memcpy(v.args[0..ids.len], ids);
    const t = if (op == .entry) Type.void else try r.checkOp(v);
    v.reg = @backingInt(t);
    v.flags.class = t.class();
    if (op == .literal) v.flags.raw = t != .bytes;
    if (op == .list) v.aux = @intFromBool(r.shape(t).fields[0].class() == .obj);
    try r.tape.append(r.gpa, v);
    return id;
}
fn literal(r: *R, data: Str, t: Type) !u16 {
    if (r.m.strings.items.len >= 65535) return error.TooManyLiterals;
    try r.m.strings.append(r.gpa, data);
    return r.add(.literal, &.{}, @intCast(r.m.strings.items.len - 1), t);
}
fn atom(r: *R, i: u32) anyerror!u16 {
    const s = r.s;
    const word = s.atom(i);
    if (word.len == 0) return error.InvalidAtom;
    if (word[0] == '"') return r.literal(try s.unquote(r.gpa, i), .bytes);
    if (s.is(i, "true") or s.is(i, "false")) return r.add(.constant, &.{@intFromBool(word[0] == 't')}, 0, .bool);
    if (std.fmt.parseInt(i64, word, 0)) |n| return r.add(.constant, &@as([4]u16, @bitCast(n)), 0, .i64) else |_| {}
    if (std.ascii.isDigit(word[0]) or (word[0] == '-' and word.len > 1 and std.ascii.isDigit(word[1]))) return r.add(.constant, &@as([4]u16, @bitCast(try std.fmt.parseFloat(f64, word))), 0, .f64);
    if (try r.lookup(word)) |id| return id;
    if (r.m.names.get(word)) |fid| return r.add(.closure, &.{}, fid, .void);
    const g = r.m.globals.get(word) orelse return error.UnknownName;
    if (s.list(g) or r.m.globals.contains(s.atom(g))) return error.InvalidGlobal;
    return r.atom(g);
}
fn local(r: *R, name: Str) ?usize {
    var j = r.locals.items.len;
    while (j > 0) {
        j -= 1;
        if (eq(u8, r.locals.items[j].name, name)) return j;
    }
    return null;
}
fn lookup(r: *R, name: Str) anyerror!?u16 {
    if (r.local(name)) |k| return r.locals.items[k].id;
    const p = r.parent orelse return null;
    const value = try p.lookup(name) orelse return null;
    for (&r.captured, 0..) |*slot, k| if (slot.* == 0 or slot.* == value) {
        slot.* = value;
        r.m.funcs.items[r.fid].captures[k] = p.ty(value);
        return try r.add(.capture, &.{}, @intCast(k), .void);
    };
    return error.TooManyCaptures;
}
fn assign(r: *R, k: usize, id: u16) !void {
    const l = &r.locals.items[k];
    if (r.ty(l.id) != r.ty(id)) return error.TypeMismatch;
    try r.undo.append(r.gpa, .{ .index = k, .old = l.id });
    l.id = id;
}
fn seq(r: *R, i: u32, stop: u32) anyerror!u16 {
    const mark = r.locals.items.len;
    const delta = r.undo.items.len;
    var j = i;
    var value: u16 = 0;
    while (j < stop) : (j = r.s.next(j)) {
        value = try r.expr(j);
        if (r.tape.items[value].op == .ret) break;
    }
    r.locals.shrinkRetainingCapacity(mark);
    var n = delta;
    for (r.undo.items[delta..]) |ch| if (ch.index < mark) {
        r.undo.items[n] = ch;
        n += 1;
    };
    r.undo.shrinkRetainingCapacity(n);
    return value;
}
fn emitBranch(r: *R, subject: u16, x: u32, stop: u32) anyerror!u16 {
    const s = r.s;
    const y = s.next(x);
    if (y == stop) return r.seq(x, stop);
    const z = s.next(y);
    const cond = if (subject == 0) try r.expr(x) else try r.add(.eq, &.{ subject, try r.atom(x) }, 0, .void);
    if (subject == 0 and z < stop) if (r.local(s.atom(y))) |k| {
        if (r.ty(r.locals.items[k].id).class() == .gp and r.local(s.atom(z)) != null)
            return r.add(.select, &.{ cond, try r.atom(y), try r.atom(z) }, 0, .void);
    };
    const br = try r.add(.branch, &.{cond}, 0, .void);
    const mark = r.undo.items.len;
    var changes: std.AutoArrayHashMapUnmanaged(usize, [2]u16) = .empty;
    defer changes.deinit(r.gpa);
    var result: [2]u16 = undefined;
    var jump: u16 = 0;
    for (0..2) |edge| {
        result[edge] = if (edge == 0) try r.seq(y, z) else if (subject != 0) try r.emitBranch(subject, z, stop) else try r.seq(z, stop);
        for (r.undo.items[mark..]) |ch| {
            const e = try changes.getOrPut(r.gpa, ch.index);
            if (!e.found_existing) e.value_ptr.* = @splat(ch.old);
            e.value_ptr.*[edge] = r.locals.items[ch.index].id;
        }
        while (r.undo.items.len > mark) {
            const change = r.undo.pop().?;
            r.locals.items[change.index].id = change.old;
        }
        if (edge == 0) jump = try r.add(.jump, &.{}, 0, .void);
    }
    const merge = try r.add(.merge, &.{}, br, .void);
    r.tape.items[br].aux = jump;
    r.tape.items[jump].aux = merge;
    const left = r.tape.items[result[0]].op == .ret;
    const right = r.tape.items[result[1]].op == .ret;
    if (left and right) return result[1];
    for (changes.keys(), changes.values()) |k, pair| if (pair[0] != pair[1]) {
        const id = if (left or right) pair[@intFromBool(left)] else try r.add(.phi, &pair, merge, .void);
        try r.assign(k, id);
    };
    if (z == stop or left) return result[1];
    if (right) return result[0];
    if (r.ty(result[0]) != r.ty(result[1])) return error.BranchMismatch;
    return if (r.ty(result[0]) == .void) 0 else r.add(.phi, &result, merge, .void);
}
fn loop(r: *R, i: u32) anyerror!u16 {
    const s = r.s;
    const summary = s.loops.get(i) orelse return error.InvalidLoop;
    const head = try r.add(.loop, &.{}, 0, .void);
    const mark = r.undo.items.len;
    for (r.locals.items, 0..) |l, k| if (summary.mutated & S.bit(l.name) != 0 or (r.ty(l.id).class() == .obj and summary.aliased & S.bit(l.name) != 0)) {
        const phi = try r.add(.phi, &.{l.id}, head, .void);
        try r.assign(k, phi);
    };
    const count = r.undo.items.len - mark;
    const cond = try r.expr(i + 2);
    const br = try r.add(.branch, &.{cond}, 0, .void);
    _ = try r.seq(s.next(i + 2), s.next(i));
    const back = try r.add(.back, &.{}, head, .void);
    const t = r.tape.items;
    t[head].aux = back;
    t[br].aux = back;
    t[head].args[1] = br;
    for (r.undo.items[mark..][0..count], 0..) |ch, k| {
        const phi = head + 1 + @as(u16, @intCast(k));
        t[phi].args[1] = r.locals.items[ch.index].id;
        r.locals.items[ch.index].id = phi;
    }
    r.undo.shrinkRetainingCapacity(mark + count);
    return 0;
}
fn expr(r: *R, i: u32) anyerror!u16 {
    const s = r.s;
    if (!s.list(i)) return r.atom(i);
    const stop = s.next(i);
    if (i + 1 >= stop) return error.EmptyForm;
    const h = try s.nameAt(i + 1);
    var x = i + 2;
    var n = s.count(x, stop);
    if (s.is(i + 1, "do")) return r.seq(x, stop);
    if (s.is(i + 1, "while")) return if (n >= 2) r.loop(i) else error.BadArity;
    if (s.is(i + 1, "if")) return if (n == 2 or n == 3) r.emitBranch(0, x, stop) else error.BadArity;
    if (s.is(i + 1, "match")) {
        if (n < 4 or n % 2 != 0 or n > 128) return error.BadArity;
        return r.emitBranch(try r.expr(x), s.next(x), stop);
    }
    if (s.is(i + 1, "let") or s.is(i + 1, "set")) {
        if (n != 2) return error.BadArity;
        const name = try s.nameAt(x);
        const v = try r.expr(x + 1);
        if (r.ty(v) == .void) return error.MissingValue;
        if (h[0] == 'l') try r.locals.append(r.gpa, .{ .name = name, .id = v }) else try r.assign(r.local(name) orelse return error.UnknownName, v);
        return 0;
    }
    if (s.is(i + 1, "fn")) {
        const fid = try r.function(i);
        var child: R = .{ .m = r.m, .s = s, .gpa = r.gpa, .parent = r, .emitter = r.emitter };
        defer child.tape.deinit(r.gpa);
        try Emit.function(&child, fid);
        var id = try r.add(.closure, &.{}, fid, .void);
        for (child.captured, 0..) |v, k| {
            if (v == 0) break;
            id = try r.add(.init_field, &.{ id, v }, @intCast(k), .void);
        }
        return id;
    }
    if (s.is(i + 1, "list") and n >= 1) {
        if (try r.typeAt(x, 0)) |elem| {
            const t = try r.intern(.{ .kind = .list, .fields = &.{elem} });
            if (n == 1) return r.add(.list, &.{}, 0, t);
            if (elem != .i64) return error.InvalidLiteral;
            const data = try r.gpa.alloc(u8, (n - 1) * 8);
            var k: usize = 0;
            x = s.next(x);
            while (x < stop) : (x = s.next(x)) {
                std.mem.writeInt(i64, data[k..][0..8], try std.fmt.parseInt(i64, s.atom(x), 0), .little);
                k += 8;
            }
            return r.literal(data, t);
        }
    }
    const ops = [_]Str{ "+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>", "<", "<=", ">", ">=", "=", "!=" };
    var aux: u16 = 0;
    const op: Op = if (r.m.names.get(h)) |id| blk: {
        aux = id;
        break :blk .call;
    } else if (try r.lookup(h)) |id| blk: {
        aux = id;
        break :blk .invoke;
    } else if (@import("host").resolve(h)) |id| blk: {
        aux = id;
        break :blk .host;
    } else if (eq(u8, h, "return")) .ret else for (ops, 0..) |word, k| {
        if (eq(u8, h, word)) break @fromBackingInt(@intCast(@backingInt(Op.add) + k));
    } else std.meta.stringToEnum(Op, h) orelse return error.UnknownForm;
    if (op == .spawn) {
        aux = 65535;
        if (n == 4) {
            aux = r.m.names.get(try s.nameAt(x)) orelse return error.UnknownName;
            x += 1;
            n -= 1;
        } else if (n != 1) return error.BadArity;
    }
    const expected: usize = switch (op) {
        .node, .call, .invoke => n,
        .yield => @min(1, n),
        .trap => 0,
        .spawn => if (aux == 65535) 1 else 3,
        .get, .field, .join, .host, .add, .sub, .mul, .div, .rem, .band, .bor, .xor, .shl, .shr, .lt, .le, .gt, .ge, .eq, .ne => 2,
        .slice, .put, .step => 3,
        .list, .bytes, .len, .pop, .save, .f64, .i64, .u8, .ret => 1,
        else => return error.UnknownForm,
    };
    if (n != expected or n > 6) return error.BadArity;
    const dest = if (op == .put or op == .pop) r.local(try s.nameAt(x)) orelse return error.UnknownName else null;
    var args: Args = @splat(0);
    for (0..n) |k| {
        if (op == .field and k == 1) {
            aux = std.fmt.parseInt(u16, s.atom(x), 10) catch return error.BadSlot;
            break;
        }
        args[k] = try r.expr(x);
        if (r.ty(args[k]) == .void) return error.MissingValue;
        x = s.next(x);
    }
    const hint = if (op == .list) try r.intern(.{ .kind = .list, .fields = &.{.i64} }) else Type.void;
    const id = try r.add(op, &args, aux, hint);
    if (dest) |k| {
        try r.assign(k, id);
        return if (op == .pop) r.add(.removed, &.{id}, 0, .void) else 0;
    }
    return id;
}
pub fn reduce(r: *R, id: u16) ![]Slot {
    r.tape.clearRetainingCapacity();
    r.locals.clearRetainingCapacity();
    r.undo.clearRetainingCapacity();
    r.fid = id;
    const f = r.m.funcs.items[id];
    _ = try r.add(.entry, &.{}, 0, .void);
    for (0..r.shape(f.sig).fields.len) |k| {
        const v = try r.add(.param, &.{}, @intCast(k), .void);
        try r.locals.append(r.gpa, .{ .name = f.names[k], .id = v });
    }
    var value = try r.seq(f.start, f.end);
    if (f.test_name != null) {
        if (r.ty(value) != try r.typeAt(r.s.aliases.get("Test") orelse return error.MissingTestType, 0)) return error.BadTest;
        const run = try r.add(.field, &.{value}, 1, .void);
        value = try r.add(.invoke, &.{}, run, .void);
    }
    if (r.tape.items[value].op != .ret) _ = try r.add(.ret, &.{if (r.shape(f.sig).result == .void) 0 else value}, 0, .void);
    return r.tape.items;
}
const Range = struct { lo: u64, hi: u64 };
fn range(t: []const Slot, id: u16, at: u16, d: u8) ?Range {
    if (d == 0 or id >= t.len) return null;
    const v = t[id];
    const a = v.args[0];
    const b = v.args[1];
    if (v.op == .constant and v.bits() <= 0xffffffff) return .{ .lo = v.bits(), .hi = v.bits() };
    if (v.op == .phi and t[v.aux].op == .loop) {
        const head = t[v.aux];
        const br = head.args[1];
        if (at <= br or at >= head.aux or br >= t.len or t[br].args[0] >= t.len) return null;
        const cmp = t[t[br].args[0]];
        const inc = t[b];
        if (cmp.op != .lt or cmp.args[0] != id or inc.op != .add or inc.args[0] != id or inc.args[1] >= t.len) return null;
        const step = t[inc.args[1]];
        // Even the last guarded increment must fit in a signed word.
        if (step.op != .constant or step.bits() == 0 or step.bits() > 0x7fffffff00000000) return null;
        const lower = range(t, a, at, d - 1) orelse return null;
        const limit = range(t, cmp.args[1], at, d - 1) orelse return null;
        if (lower.lo >= limit.hi) return null;
        return .{ .lo = lower.lo, .hi = limit.hi - 1 };
    }
    if (v.op != .add and v.op != .sub and v.op != .mul and v.op != .band) return null;
    const y = range(t, b, at, d - 1) orelse return null;
    if (v.op == .band) return .{ .lo = 0, .hi = y.hi };
    const x = range(t, a, at, d - 1) orelse return null;
    const z: Range = switch (v.op) {
        .add => .{ .lo = x.lo + y.lo, .hi = x.hi + y.hi },
        .sub => if (x.lo >= y.hi) .{ .lo = x.lo - y.hi, .hi = x.hi - y.lo } else return null,
        else => .{ .lo = x.lo * y.lo, .hi = x.hi * y.hi },
    };
    return if (z.hi <= 0xffffffff) z else null;
}
fn preserves(t: []const Slot, k: u16, id: u16, d: u8) bool {
    if (k == id) return true;
    if (k >= t.len or d == 0) return false;
    const v = t[k];
    if (v.op == .phi) {
        if (v.aux >= k or t[v.aux].op != .loop or !preserves(t, v.args[1], k, d - 1)) return false;
    } else if (v.op != .put) return false;
    return preserves(t, v.args[0], id, d - 1);
}
fn length(r: *R, id: u16, d: u8) ?u64 {
    const t = r.tape.items;
    if (d == 0 or id >= t.len) return null;
    const v = t[id];
    const a = v.args[0];
    return switch (v.op) {
        .bytes, .list => if (t[a].op == .constant) t[a].bits() else null,
        .literal => r.m.strings.items[v.aux].len / @as(u64, if (v.ty() == .bytes) 1 else 8),
        .join => (r.length(a, d - 1) orelse return null) +| (r.length(v.args[1], d - 1) orelse return null),
        .put => r.length(a, d - 1),
        .phi => if (t[v.aux].op == .loop and preserves(t, v.args[1], id, 10)) r.length(a, d - 1) else null,
        else => null,
    };
}
pub fn verify(r: *R) !void {
    const t = r.tape.items;
    const bad = error.InvalidTape;
    if (t.len == 0 or t[0].op != .entry or t[0].args[0] != 0) return bad;
    var stack: [256]u16 = undefined;
    var depth: usize = 0;
    var nesting: u16 = 0;
    var returned = false;
    var arms: [256]bool = undefined;
    for (t, 0..) |*v, k| {
        const i: u16 = @intCast(k);
        const x = v.args;
        v.last_use = nesting;
        const aux = v.aux;
        if (v.reg >= r.m.shapes.items.len + 7 or v.flags.class != v.ty().class()) return bad;
        for (v.operands(), 0..) |u, j| {
            if (u >= t.len or (u != 0 and u >= i and !(v.op == .phi and j == 1))) return bad;
        }
        if (v.op == .invoke and (aux == 0 or aux >= i)) return bad;
        if (try r.checkOp(v.*) != v.ty()) return bad;
        if (v.flags.skip or v.flags.fused or (v.flags.hoist and v.op != .phi)) return bad;
        v.flags.unique = switch (v.op) {
            .bytes, .list, .literal, .join, .slice, .put, .pop => true,
            else => false,
        };
        v.flags.hoist = false;
        if (v.op != .literal) v.flags.raw = false;
        if (v.op == .list and v.aux != @intFromBool(r.shape(v.ty()).fields[0].class() == .obj)) return bad;
        if (v.op == .literal and v.flags.raw != (v.ty() != .bytes)) return bad;
        if (v.op == .removed and x[0] + 1 != i) return bad;
        switch (v.op) {
            .entry => if (i != 0) return bad,
            .loop, .branch => {
                if (aux <= i or aux >= t.len or depth == stack.len) return bad;
                if (v.op == .loop and (t[aux].op != .back or t[aux].aux != i or x[1] <= i or x[1] >= aux or t[x[1]].op != .branch or t[x[1]].aux != aux)) return bad;
                if (v.op == .branch and t[aux].op == .back) {
                    if (depth == 0 or t[stack[depth - 1]].args[1] != i) return bad;
                    continue;
                }
                if (v.op == .loop) nesting += 1;
                stack[depth] = i;
                depth += 1;
            },
            .ret => returned = true,
            .jump => {
                if (depth == 0 or t[stack[depth - 1]].aux != i or aux <= i or aux >= t.len or t[aux].op != .merge) return bad;
                arms[depth - 1] = returned;
                returned = false;
            },
            .merge, .back => {
                if (depth == 0 or stack[depth - 1] != aux) return bad;
                if (v.op == .back) {
                    if (t[aux].op != .loop or t[aux].aux != i) return bad;
                    nesting -= 1;
                    returned = false;
                } else {
                    if (t[aux].op != .branch or t[aux].aux >= i or t[t[aux].aux].op != .jump or t[t[aux].aux].aux != i) return bad;
                    returned = returned and arms[depth - 1];
                }
                depth -= 1;
            },
            .phi => {
                if (aux >= i or x[1] == 0 or (i != aux + 1 and (t[i - 1].op != .phi or t[i - 1].aux != aux))) return bad;
                const end = if (t[aux].op == .loop) t[aux].aux else if (t[aux].op == .merge) aux else return bad;
                if (x[0] >= aux or x[1] >= end) return bad;
                if (t[aux].op == .loop and v.flags.class == .obj) {
                    const invariant = preserves(t, x[1], i, 10);
                    v.flags.unique = invariant and t[x[0]].flags.unique;
                    v.flags.hoist = invariant and (x[1] == i or (t[x[1]].op == .put and t[x[1]].args[0] == i));
                }
            },
            .rem, .div => v.flags.raw = t[x[1]].op == .constant and t[x[1]].bits() != 0 and t[x[1]].bits() != std.math.maxInt(u64),
            .get, .put => {
                const size = r.length(x[0], 8) orelse 0;
                const index = range(t, x[1], i, 6);
                const proven = index != null and index.?.hi < size;
                if (!v.flags.checked and !proven) return error.UnsafeAccess;
                v.flags.checked = !proven;
                const bytes = r.ty(x[0]) == .bytes;
                const fits = v.op == .get or !bytes or (if (range(t, x[2], i, 6)) |z| z.hi < 256 else false);
                v.flags.raw = proven and fits and (if (v.op == .get) v.flags.class else t[x[2]].flags.class) == .gp;
                v.aux = if (bytes) 1 else 8;
            },
            else => {},
        }
    }
    if (depth != 0 or !returned) return bad;
}
