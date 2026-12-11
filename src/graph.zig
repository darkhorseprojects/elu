const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const emit = @import("emit.zig");

const TypeId = ty.TypeId;
const Pool = elu.Pool;
const Machine = elu.Machine;
const MAGIC = "ELUG";
const VERSION: u32 = 1;
const MAX_DEPTH: usize = 64;
const MAX_CHILD_DEPTH: usize = 16;

const Hdr = extern struct {
    magic: [4]u8,
    ver: u32,
    kind: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
    ntypes: u32,
    nsyms: u32,
    nunits: u32,
    nrecs: u32,
    nframes: u32 = 0,
    nslots: u32 = 0,
    rty_or_handles: u32 = 0,
    rval: u64 = 0,
    fuel_left: u64 = 0,
    bytes_limit: u64 = 0,
};
comptime {
    std.debug.assert(@sizeOf(Hdr) == 64);
}
const FrameRec = extern struct { unit_idx: u32, fn_idx: u32, yield_idx: u32, slots_off: u32, ret_slot: u32, closure_ref: u32 };
const TypeWord = packed struct(u32) { kind: u8, signed: bool, _p0: u7 = 0, bits: u8, _p1: u8 = 0 };
pub const ViewOpts = struct { fuel_limit: u64 = std.math.maxInt(u64), payer: ?*Machine = null };

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,
    fn val(self: *Reader, comptime T: type) !T {
        if (self.bytes.len - self.pos < @sizeOf(T)) return error.MalformedGraph;
        defer self.pos += @sizeOf(T);
        return std.mem.bytesToValue(T, self.bytes[self.pos..][0..@sizeOf(T)]);
    }
    fn take(self: *Reader, len: u64) ![]const u8 {
        if (len > self.bytes.len - self.pos) return error.MalformedGraph;
        const n: usize = @intCast(len);
        defer self.pos += n;
        return self.bytes[self.pos .. self.pos + n];
    }
    fn slice(self: *Reader) ![]const u8 {
        return self.take(try self.val(u32));
    }
};
const Writer = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    fn deinit(self: *Writer) void {
        self.buf.deinit(self.alloc);
    }
    fn val(self: *Writer, v: anytype) !void {
        try self.buf.appendSlice(self.alloc, std.mem.asBytes(&v));
    }
    fn slice(self: *Writer, s: []const u8) !void {
        try self.val(@as(u32, @intCast(s.len)));
        try self.buf.appendSlice(self.alloc, s);
    }
};

fn readHdr(rd: *Reader, exp_kind: ?u8) !Hdr {
    const hdr = try rd.val(Hdr);
    if (!std.mem.eql(u8, &hdr.magic, MAGIC) or hdr.ver != VERSION or hdr.kind != (exp_kind orelse hdr.kind) or hdr.kind > 1) return error.MalformedGraph;
    if (hdr.ntypes > 65536 or hdr.nsyms > 65536 or hdr.nunits > 1024 or hdr.nrecs > 1_000_000) return error.MalformedGraph;
    return hdr;
}
fn fnIndex(fp: *const emit.Fn) !u32 {
    return @intCast(std.mem.indexOfScalar(*emit.Fn, fp.unit.fns, @constCast(fp)) orelse return error.UnserializableValue);
}
fn resolveTypedRef(types: *const ty.Table, ptrs: []const u64, slot: *u64, expected_ty: TypeId, allow_null: bool) !void {
    if (slot.* == 0) return if (allow_null or types.get(expected_ty).kind == .opt) {} else error.MalformedGraph;
    if (elu.hostId(slot.*) != null or slot.* > ptrs.len) return error.MalformedGraph;
    const p = ptrs[@intCast(slot.* - 1)];
    if (!types.objMatches(expected_ty, Pool.hdr(p).ty)) return error.MalformedGraph;
    Pool.retain(p);
    slot.* = p;
}
fn decodeVal(types: *const ty.Table, ptrs: []const u64, smap: []const u32, slot: *u64, t: TypeId, allow_null: bool) !void {
    if (types.isRef(t)) try resolveTypedRef(types, ptrs, slot, t, allow_null) else if (t == ty.SYMBOL) {
        if (slot.* >= smap.len) return error.MalformedGraph;
        slot.* = smap[@intCast(slot.*)];
    } else if (ty.normScalar(types.get(t), slot.*) != slot.*) return error.MalformedGraph;
}
fn readTypes(rt: *elu.Runtime, alloc: std.mem.Allocator, rd: *Reader, ntypes: u32) ![]TypeId {
    const tmap = try alloc.alloc(TypeId, ntypes);
    errdefer alloc.free(tmap);
    for (0..ntypes) |i| {
        const tw = try rd.val(TypeWord);
        const inn_i = try rd.val(u32);
        const nf = try rd.val(u32);
        if (nf > 4096 or tw.kind > @backingInt(ty.Kind.@"union")) return error.MalformedGraph;
        const kind: ty.Kind = @fromBackingInt(tw.kind);
        if (kind == .handle) return error.MalformedGraph;
        const inner: TypeId = if ((kind == .node and nf == 0) or kind == .fn_type or kind == .opt) blk: {
            if (inn_i >= i) return error.MalformedGraph;
            break :blk tmap[inn_i];
        } else 0;
        const fs = try alloc.alloc(ty.Field, nf);
        defer alloc.free(fs);
        for (0..nf) |fi| {
            const ft_i = try rd.val(u32);
            const fnm = try rd.slice();
            if (ft_i >= i or (fnm.len > 0 and !std.unicode.utf8ValidateSlice(fnm))) return error.MalformedGraph;
            fs[fi] = .{ .name = fnm, .ty = tmap[ft_i] };
        }
        tmap[i] = switch (kind) {
            .unit => ty.UNIT,
            .bool => ty.BOOL,
            .symbol => ty.SYMBOL,
            .never => ty.NEVER,
            .any => ty.ANY,
            .int => try rt.types.internInt(tw.signed, tw.bits),
            .float => if (tw.bits == 32) ty.F32 else if (tw.bits == 64) ty.F64 else return error.MalformedGraph,
            .opt => try rt.types.internOpt(inner),
            .@"union" => if (nf > 0) try rt.types.intern(.@"union", fs, 0) else return error.MalformedGraph,
            .node => if (nf == 0) try rt.types.internNode(inner) else try rt.types.intern(.node, fs, 0),
            .fn_type => try rt.types.intern(.fn_type, fs, inner),
            .handle => unreachable,
        };
    }
    return tmap;
}

const IdMap = std.AutoArrayHashMapUnmanaged(u64, u32);
const Encoder = struct {
    alloc: std.mem.Allocator,
    m: *const Machine,
    types: *const ty.Table,
    tmap: IdMap = .empty,
    smap: IdMap = .empty,
    umap: IdMap = .empty,
    omap: IdMap = .empty,
    recs: std.ArrayList(Rec) = .empty,
    work_left: u64,
    payer: ?*Machine,
    const Rec = struct { ptr: u64, ty_idx: u32, length: u32, pay: []u8 };

    fn deinit(self: *Encoder) void {
        self.tmap.deinit(self.alloc);
        self.smap.deinit(self.alloc);
        self.umap.deinit(self.alloc);
        self.omap.deinit(self.alloc);
        for (self.recs.items) |r| self.alloc.free(r.pay);
        self.recs.deinit(self.alloc);
    }
    fn chargeWork(self: *Encoder, cost: u64) !void {
        if (self.payer) |pm| try pm.chargeFuel(cost);
        if (cost > self.work_left) return error.FuelExhausted;
        self.work_left -= cost;
    }
    fn addType(self: *Encoder, id: TypeId, depth: usize) anyerror!u32 {
        if (depth > MAX_DEPTH) return error.UnserializableValue;
        if (self.tmap.get(id)) |i| return i;
        try self.chargeWork(1);
        const d = self.types.get(id);
        if (d.kind == .handle) return error.UnserializableValue;
        if (ty.hasInner(d)) _ = try self.addType(d.inner, depth + 1);
        for (d.fields) |f| _ = try self.addType(f.ty, depth + 1);
        const idx: u32 = @intCast(self.tmap.count());
        try self.tmap.put(self.alloc, id, idx);
        return idx;
    }
    fn addSym(self: *Encoder, id: u32) !u32 {
        if (self.smap.get(id)) |i| return i;
        const idx: u32 = @intCast(self.smap.count());
        try self.smap.put(self.alloc, id, idx);
        return idx;
    }
    fn addUnit(self: *Encoder, u: *const emit.CodeUnit) !u32 {
        if (u.has_ext_bindings) return error.UnserializableValue;
        const k = @intFromPtr(u);
        if (self.umap.get(k)) |i| return i;
        if (u.expected) |et| _ = try self.addType(et, 0);
        const idx: u32 = @intCast(self.umap.count());
        try self.umap.put(self.alloc, k, idx);
        return idx;
    }
    fn encodeVal(self: *Encoder, t: TypeId, bits: u64, depth: usize) anyerror!u64 {
        const d = self.types.get(t);
        if (d.kind == .handle) return error.UnserializableValue;
        if (!self.types.isRef(t)) return if (t == ty.SYMBOL) try self.addSym(@intCast(bits)) else bits;
        if (bits == 0) return if (d.kind == .opt) 0 else error.UnserializableValue;
        return if (elu.hostId(bits) != null) error.UnserializableValue else try self.addObj(bits, depth);
    }
    const EncCb = struct { e: *Encoder, depth: usize };
    fn encSlotCb(cx: EncCb, slot: *u64, st: TypeId) !void {
        slot.* = try cx.e.encodeVal(st, slot.*, cx.depth + 1);
    }

    fn addObj(self: *Encoder, ptr: u64, depth: usize) anyerror!u32 {
        if (depth > MAX_DEPTH) return error.UnserializableValue;
        if (self.omap.get(ptr)) |id| return id;
        if (!Pool.isLive(ptr)) return error.InvalidReference;
        const h = Pool.hdr(ptr);
        const d = self.types.get(h.ty);
        if (d.kind == .handle) return error.UnserializableValue;
        const pl = self.types.payloadLen(h.ty, h.length);
        try self.chargeWork(1 + pl / 64);
        const tid = try self.addType(h.ty, 0);
        const id: u32 = @intCast(self.recs.items.len + 1);
        try self.omap.put(self.alloc, ptr, id);
        try self.recs.append(self.alloc, .{ .ptr = ptr, .ty_idx = tid, .length = h.length, .pay = &.{} });
        const pay = try self.alloc.alloc(u8, pl);
        errdefer self.alloc.free(pay);
        if (pl > 0) @memcpy(pay, Pool.payload(h)[0..pl]);
        if (d.kind == .any) self.recs.items[id - 1].length = try self.addType(h.length, 0);
        try self.types.forEachSlot(.all, h.ty, h.length, pay.ptr, EncCb{ .e = self, .depth = depth }, encSlotCb);
        if (d.kind == .fn_type) {
            const fp: *const emit.Fn = @ptrFromInt(std.mem.readInt(u64, pay[0..8], .little));
            std.mem.writeInt(u64, pay[0..8], (@as(u64, try self.addUnit(fp.unit)) << 32) | try fnIndex(fp), .little);
        }
        self.recs.items[id - 1].pay = pay;
        return id;
    }
    fn writeCommon(self: *Encoder, w: *Writer, hdr: Hdr) !void {
        try w.val(hdr);
        for (self.tmap.keys()) |tid| {
            const d = self.types.get(@intCast(tid));
            try w.val(TypeWord{ .kind = @backingInt(d.kind), .signed = d.signed, .bits = d.bits });
            try w.val(if (ty.hasInner(d)) self.tmap.get(d.inner).? else @as(u32, 0));
            try w.val(@as(u32, @intCast(d.fields.len)));
            for (d.fields) |f| {
                try w.val(self.tmap.get(f.ty).?);
                try w.slice(f.name);
            }
        }
        for (self.smap.keys()) |sid| try w.slice(self.m.rt.sym(@intCast(sid)));
        for (self.umap.keys()) |uk| {
            const u: *const emit.CodeUnit = @ptrFromInt(uk);
            try w.slice(u.root_src);
            try w.slice(u.env_graph);
            try w.val(if (u.expected) |et| self.tmap.get(et).? + 1 else @as(u32, 0));
            try w.val(@as(u32, @intCast(u.imports.len)));
            for (u.imports) |imp| {
                try w.slice(imp.space);
                try w.slice(imp.name);
                try w.slice(imp.src);
            }
        }
        for (self.recs.items) |r| {
            try w.val(r.ty_idx);
            try w.val(r.length);
            try w.slice(r.pay);
        }
    }
};

pub fn view(alloc: std.mem.Allocator, m: *const Machine, root: elu.Value, opts: ViewOpts) ![]u8 {
    if (root.ty == ty.HANDLE) return viewMachineDepth(alloc, m.getChild(root.bits) orelse return error.InvalidHandle, opts, 0);
    var enc: Encoder = .{ .alloc = alloc, .m = m, .types = &m.rt.types, .work_left = opts.fuel_limit, .payer = opts.payer };
    defer enc.deinit();
    const rty = try enc.addType(root.ty, 0);
    const rval = try enc.encodeVal(root.ty, root.bits, 0);
    var w: Writer = .{ .alloc = alloc };
    errdefer w.deinit();
    try enc.writeCommon(&w, .{ .magic = MAGIC.*, .ver = VERSION, .kind = 0, .ntypes = @intCast(enc.tmap.count()), .nsyms = @intCast(enc.smap.count()), .nunits = @intCast(enc.umap.count()), .nrecs = @intCast(enc.recs.items.len), .rty_or_handles = rty, .rval = rval });
    return w.buf.toOwnedSlice(alloc);
}
pub fn viewMachine(alloc: std.mem.Allocator, ch: *const Machine, opts: ViewOpts) ![]u8 {
    return viewMachineDepth(alloc, ch, opts, 0);
}
fn viewMachineDepth(alloc: std.mem.Allocator, ch: *const Machine, opts: ViewOpts, depth: usize) anyerror![]u8 {
    if (depth > MAX_CHILD_DEPTH or ch.grants != 0 or ch.state != .ready) return error.UnserializableValue;
    var enc: Encoder = .{ .alloc = alloc, .m = ch, .types = &ch.rt.types, .work_left = opts.fuel_limit, .payer = opts.payer };
    defer enc.deinit();
    var frecs: std.ArrayList(FrameRec) = .empty;
    defer frecs.deinit(alloc);
    var eslots: std.ArrayList(u64) = .empty;
    defer eslots.deinit(alloc);
    for (ch.frames.items) |fr| {
        const ui = try enc.addUnit(fr.func.unit);
        const fi = try fnIndex(fr.func);
        const yi = fr.func.yieldIdx(fr.resume_off) orelse return error.UnserializableValue;
        const cl_ref: u32 = if (fr.closure != 0) try enc.addObj(fr.closure, 0) else 0;
        const off: u32 = @intCast(eslots.items.len);
        for (fr.func.slots, 0..) |st, si| {
            const raw = ch.slots.items[fr.slots_off + si];
            try eslots.append(alloc, if (ch.rt.types.isRef(st) and raw == 0) 0 else if (st == ty.HANDLE) raw else try enc.encodeVal(st, raw, 0));
        }
        try frecs.append(alloc, .{ .unit_idx = ui, .fn_idx = fi, .yield_idx = yi, .slots_off = off, .ret_slot = fr.ret_slot, .closure_ref = cl_ref });
    }
    var hw: Writer = .{ .alloc = alloc };
    defer hw.deinit();
    for (ch.handles.items) |sl| {
        try hw.val(@as(u8, if (sl.kind == .empty) 0 else if (sl.kind == .child) 1 else return error.UnserializableValue));
        try hw.val(sl.gen);
        if (sl.kind == .child) {
            const sb = try viewMachineDepth(alloc, sl.kind.child, .{ .fuel_limit = enc.work_left, .payer = opts.payer }, depth + 1);
            defer alloc.free(sb);
            try hw.slice(sb);
        }
    }
    var w: Writer = .{ .alloc = alloc };
    errdefer w.deinit();
    try enc.writeCommon(&w, .{ .magic = MAGIC.*, .ver = VERSION, .kind = 1, .ntypes = @intCast(enc.tmap.count()), .nsyms = @intCast(enc.smap.count()), .nunits = @intCast(enc.umap.count()), .nrecs = @intCast(enc.recs.items.len), .nframes = @intCast(frecs.items.len), .nslots = @intCast(eslots.items.len), .rty_or_handles = @intCast(ch.handles.items.len), .fuel_left = ch.fuel, .bytes_limit = ch.allowance.bytes });
    for (frecs.items) |fr| try w.val(fr);
    for (eslots.items) |sv| try w.val(sv);
    try w.buf.appendSlice(alloc, hw.buf.items);
    return w.buf.toOwnedSlice(alloc);
}

const DecState = struct {
    hdr: Hdr,
    tmap: []TypeId,
    smap: []u32,
    units: []*emit.CodeUnit,
    ptrs: []u64,
    fn deinit(self: *DecState, m: *Machine, alloc: std.mem.Allocator) void {
        for (self.ptrs) |ptr| if (ptr != 0) m.activePool().release(&m.rt.types, ptr);
        alloc.free(self.tmap);
        alloc.free(self.smap);
        alloc.free(self.units);
        alloc.free(self.ptrs);
    }
};
fn decodeCommon(m: *Machine, alloc: std.mem.Allocator, rd: *Reader, hdr: Hdr) !DecState {
    try m.chargeFuel(1 + hdr.ntypes + hdr.nsyms + hdr.nrecs);
    const tmap = try readTypes(m.rt, alloc, rd, hdr.ntypes);
    errdefer alloc.free(tmap);
    const smap = try alloc.alloc(u32, hdr.nsyms);
    errdefer alloc.free(smap);
    for (0..hdr.nsyms) |i| {
        const s = try rd.slice();
        if (!std.unicode.utf8ValidateSlice(s)) return error.MalformedGraph;
        smap[i] = try m.rt.internSymbol(s);
    }
    const units = try alloc.alloc(*emit.CodeUnit, hdr.nunits);
    errdefer alloc.free(units);
    var local_diag: elu.Diag = .{};
    for (0..hdr.nunits) |i| {
        const rsrc = try rd.slice();
        const eg = try rd.slice();
        const exp_p1 = try rd.val(u32);
        const nimp = try rd.val(u32);
        if (nimp > 1024) return error.MalformedGraph;
        const imps = try alloc.alloc(emit.Import, nimp);
        defer alloc.free(imps);
        for (0..nimp) |ii| imps[ii] = .{ .space = try rd.slice(), .name = try rd.slice(), .src = try rd.slice() };
        const exp_ty: ?TypeId = if (exp_p1 == 0) null else if (exp_p1 - 1 < tmap.len) tmap[exp_p1 - 1] else return error.MalformedGraph;
        units[i] = (try m.compileAndOwn(rsrc, .{ .env = if (eg.len > 0) .{ .graph = eg } else .none, .expected = exp_ty, .grants = 0, .pinned_imports = imps, .diag = &local_diag })).unit;
    }
    const ptrs = try alloc.alloc(u64, hdr.nrecs);
    @memset(ptrs, 0);
    errdefer {
        for (ptrs) |p| if (p != 0) m.activePool().freeRaw(p);
        alloc.free(ptrs);
    }
    const types = &m.rt.types;
    for (0..hdr.nrecs) |i| {
        const ti = try rd.val(u32);
        const len = try rd.val(u32);
        const pay = try rd.slice();
        if (ti >= tmap.len) return error.MalformedGraph;
        const oty = tmap[ti];
        const od = types.get(oty);
        if (!types.isRef(oty) or (od.kind == .opt and (!types.isBoxedOpt(oty) or len != 1)) or (types.isRecord(oty) and len != od.fields.len) or (od.kind == .@"union" and len >= od.fields.len) or (od.kind == .any and (len >= tmap.len or tmap[len] == ty.NEVER))) return error.MalformedGraph;
        const real_len: u32 = if (od.kind == .any) tmap[len] else len;
        if (pay.len != types.payloadLen(oty, real_len)) return error.MalformedGraph;
        if (types.isVec(oty) and od.inner == ty.BOOL and pay.len > 0) {
            const rem: u3 = @intCast(real_len & 7);
            if (rem != 0 and (pay[pay.len - 1] >> rem) != 0) return error.MalformedGraph;
        }
        const h = try m.allocObj(oty, real_len, pay.len);
        ptrs[i] = @intFromPtr(h);
        const dst = Pool.payload(h);
        if (pay.len > 0) @memcpy(dst[0..pay.len], pay);
        if (od.kind == .fn_type) {
            const pf = std.mem.readInt(u64, dst[0..8], .little);
            const ui: usize = @intCast(pf >> 32);
            const fi: usize = @intCast(pf & 0xffffffff);
            if (ui >= units.len or fi >= units[ui].fns.len) return error.MalformedGraph;
            const fp = units[ui].fns[fi];
            if (fp.sig != oty or fp.captures.len != real_len) return error.MalformedGraph;
            std.mem.writeInt(u64, dst[0..8], @intFromPtr(fp), .little);
        }
    }
    const col = try alloc.alloc(u2, hdr.nrecs);
    defer alloc.free(col);
    @memset(col, 0);
    const Dec = struct {
        t: *const ty.Table,
        ps: []const u64,
        sm: []const u32,
        c: []u2,
        fn cb(cx: struct { @This(), usize }, sl: *u64, st: TypeId) !void {
            const raw = sl.*;
            try decodeVal(cx[0].t, cx[0].ps, cx[0].sm, sl, st, false);
            if (cx[0].t.isRef(st) and raw != 0) try cx[0].go(@intCast(raw - 1), cx[1]);
        }
        fn go(s: @This(), i: u32, d: usize) anyerror!void {
            if (d > MAX_DEPTH or s.c[i] == 1) return error.MalformedGraph;
            if (s.c[i] == 2) return;
            s.c[i] = 1;
            const h = Pool.hdr(s.ps[i]);
            try s.t.forEachSlot(.all, h.ty, h.length, Pool.payload(h), .{ s, d + 1 }, cb);
            s.c[i] = 2;
        }
    };
    for (0..hdr.nrecs) |i| try (Dec{ .t = types, .ps = ptrs, .sm = smap, .c = col }).go(@intCast(i), 0);
    return .{ .hdr = hdr, .tmap = tmap, .smap = smap, .units = units, .ptrs = ptrs };
}

pub fn restore(m: *Machine, bytes: []const u8) !elu.Value {
    return restoreKind(m, bytes, 0);
}
pub fn restoreKind(m: *Machine, bytes: []const u8, exp_kind: ?u8) !elu.Value {
    var tx = m.beginMetaTx();
    defer tx.rollback();
    var rd: Reader = .{ .bytes = bytes };
    const hdr = try readHdr(&rd, exp_kind);
    if (hdr.kind == 1) {
        if (m.settleSlice()) return error.FuelExhausted;
        const start: elu.Allowance = .{ .fuel = m.fuel, .bytes = m.allowance.bytes -| m.memUsed() };
        var bgt = start;
        const ch = try restoreMachineDepth(m.rt, bytes, &bgt, 0, true);
        errdefer ch.close();
        const cid = try m.attach(ch, start.fuel - bgt.fuel, start.bytes - bgt.bytes);
        try tx.commit();
        return .{ .ty = ty.HANDLE, .bits = cid };
    }
    const alloc = m.allocator();
    var dec = try decodeCommon(m, alloc, &rd, hdr);
    defer dec.deinit(m, alloc);
    if (rd.pos != bytes.len or dec.hdr.rty_or_handles >= dec.tmap.len) return error.MalformedGraph;
    const rty = dec.tmap[dec.hdr.rty_or_handles];
    var rval = dec.hdr.rval;
    try decodeVal(&m.rt.types, dec.ptrs, dec.smap, &rval, rty, false);
    try tx.commit();
    return .{ .ty = rty, .bits = rval };
}
pub fn restoreMachine(rt: *elu.Runtime, bytes: []const u8, allowance: elu.Allowance) !*Machine {
    var bgt = allowance;
    return restoreMachineDepth(rt, bytes, &bgt, 0, false);
}
fn restoreMachineDepth(rt: *elu.Runtime, bytes: []const u8, budget: *elu.Allowance, depth: usize, strict: bool) anyerror!*Machine {
    if (depth > MAX_CHILD_DEPTH) return error.MalformedGraph;
    var rd: Reader = .{ .bytes = bytes };
    const ph = try readHdr(&rd, 1);
    if (strict and (ph.fuel_left > budget.fuel or ph.bytes_limit > budget.bytes)) return error.InsufficientAllowance;
    const own_allow: elu.Allowance = .{ .fuel = @min(budget.fuel, ph.fuel_left), .bytes = @min(budget.bytes, if (strict or ph.bytes_limit > 0) ph.bytes_limit else budget.bytes) };
    budget.fuel -= own_allow.fuel;
    budget.bytes -= own_allow.bytes;
    const m = try Machine.init(rt, own_allow, 0);
    errdefer m.close();
    var tx = m.beginMetaTx();
    defer tx.rollback();
    const alloc = m.allocator();
    var dec = try decodeCommon(m, alloc, &rd, ph);
    defer dec.deinit(m, alloc);
    if (dec.hdr.nframes > 4096 or dec.hdr.nslots > 1_000_000 or dec.hdr.rty_or_handles > elu.MAX_HANDLES) return error.MalformedGraph;
    const frecs = try alloc.alloc(FrameRec, dec.hdr.nframes);
    defer alloc.free(frecs);
    for (0..dec.hdr.nframes) |i| frecs[i] = try rd.val(FrameRec);
    m.slots.appendNTimes(alloc, 0, dec.hdr.nslots) catch return error.MemoryExhausted;
    var exp_off: usize = 0;
    for (frecs, 0..) |fr, idx| {
        if (fr.unit_idx >= dec.units.len or fr.fn_idx >= dec.units[fr.unit_idx].fns.len) return error.MalformedGraph;
        const fp = dec.units[fr.unit_idx].fns[fr.fn_idx];
        if (fr.yield_idx >= fp.yields.len or fr.slots_off != exp_off or exp_off + fp.slots.len > m.slots.items.len) return error.MalformedGraph;
        if (if (idx == 0) fr.ret_slot != elu.NONE_SLOT else blk: {
            const prev = m.frames.items[idx - 1];
            break :blk fr.ret_slot < prev.slots_off or fr.ret_slot >= prev.slots_off + prev.func.slots.len or prev.func.slots[fr.ret_slot - prev.slots_off] != rt.types.get(fp.sig).inner;
        }) return error.MalformedGraph;
        var cl: u64 = fr.closure_ref;
        if (cl != 0) try resolveTypedRef(&rt.types, dec.ptrs, &cl, fp.sig, false) else if (fp.captures.len > 0) return error.MalformedGraph;
        errdefer if (cl != 0) m.activePool().release(&rt.types, cl);
        if (cl != 0 and Pool.slots(cl)[0] != @intFromPtr(fp)) return error.MalformedGraph;
        errdefer for (fp.slots, 0..) |st, j| if (rt.types.isRef(st)) m.activePool().release(&rt.types, m.slots.items[exp_off + j]);
        for (fp.slots, 0..) |st, si| {
            var v = try rd.val(u64);
            if (st != ty.HANDLE) try decodeVal(&rt.types, dec.ptrs, dec.smap, &v, st, true);
            m.slots.items[exp_off + si] = v;
        }
        m.frames.append(alloc, .{ .func = fp, .closure = cl, .slots_off = fr.slots_off, .resume_off = fp.yields[fr.yield_idx], .ret_slot = fr.ret_slot, .own_closure = cl != 0 }) catch return error.MemoryExhausted;
        exp_off += fp.slots.len;
    }
    if (exp_off != m.slots.items.len) return error.MalformedGraph;
    for (0..dec.hdr.rty_or_handles) |_| {
        const tag = try rd.val(u8);
        const sl: @import("machine.zig").HandleSlot = .{ .gen = @max(try rd.val(u48), 1), .kind = if (tag == 0) .empty else if (tag == 1) .{ .child = try restoreMachineDepth(rt, try rd.slice(), budget, depth + 1, true) } else return error.MalformedGraph };
        errdefer if (sl.kind == .child) sl.kind.child.close();
        m.handles.append(alloc, sl) catch return error.MemoryExhausted;
    }
    if (rd.pos != bytes.len) return error.MalformedGraph;
    try tx.commit();
    return m;
}
pub fn peekRootType(rt: *elu.Runtime, alloc: std.mem.Allocator, bytes: []const u8) !TypeId {
    var rd: Reader = .{ .bytes = bytes };
    const hdr = try readHdr(&rd, 0);
    if (hdr.rty_or_handles >= hdr.ntypes) return error.MalformedGraph;
    const tmap = try readTypes(rt, alloc, &rd, hdr.ntypes);
    defer alloc.free(tmap);
    return tmap[hdr.rty_or_handles];
}
