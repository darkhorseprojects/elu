const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const emit = @import("emit.zig");
const heap = @import("heap.zig");
const mach = @import("machine.zig");
const comp = @import("compile.zig");

const TypeId = ty.TypeId;
const MAGIC = "ELUG";
const VERSION: u32 = 8;
const MAX_DEPTH: usize = 64;
const MAX_CHILD_DEPTH: usize = 16;

const Rec = struct { obj_ty: TypeId, length: u32, payload: []const u8, unit_idx: u32 = 0, fn_idx: u32 = 0 };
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

fn readVal(comptime T: type, bytes: []const u8, pos: *usize) !T {
    if (bytes.len - pos.* < @sizeOf(T)) return error.MalformedGraph;
    defer pos.* += @sizeOf(T);
    return std.mem.bytesToValue(T, bytes[pos.*..][0..@sizeOf(T)]);
}
fn readBytes(bytes: []const u8, pos: *usize, len: u64) ![]const u8 {
    if (len > bytes.len - pos.*) return error.MalformedGraph;
    const n: usize = @intCast(len);
    defer pos.* += n;
    return bytes[pos.* .. pos.* + n];
}
fn readSlice(bytes: []const u8, pos: *usize) ![]const u8 {
    return readBytes(bytes, pos, try readVal(u32, bytes, pos));
}
fn putVal(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: anytype) !void {
    try out.appendSlice(alloc, std.mem.asBytes(&v));
}
fn putSlice(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    try putVal(out, alloc, @as(u32, @intCast(s.len)));
    try out.appendSlice(alloc, s);
}

fn resolveTypedRef(types: *const ty.Table, ptrs: []const u64, slot: *u64, expected_ty: TypeId, allow_null: bool) !void {
    if (slot.* == 0) return if (allow_null or types.descs.items[expected_ty].kind == .opt) {} else error.MalformedGraph;
    if (elu.hostId(slot.*) != null or slot.* > ptrs.len) return error.MalformedGraph;
    const p = ptrs[@intCast(slot.* - 1)];
    if (!types.objMatches(expected_ty, heap.Arena.hdr(p).ty)) return error.MalformedGraph;
    slot.* = p;
}
fn decodeVal(types: *const ty.Table, ptrs: []const u64, smap: []const u32, slot: *u64, t: TypeId, allow_null: bool) !void {
    if (types.isRef(t)) try resolveTypedRef(types, ptrs, slot, t, allow_null) else if (t == ty.SYMBOL) {
        if (slot.* >= smap.len) return error.MalformedGraph;
        slot.* = smap[@intCast(slot.*)];
    } else if (ty.normScalar(types.descs.items[t], slot.*) != slot.*) return error.MalformedGraph;
}

const Encoder = struct {
    alloc: std.mem.Allocator,
    m: *const mach.Machine,
    allow_handles: bool = false,
    fuel_limit: u64 = std.math.maxInt(u64),
    work: u64 = 0,
    units: std.AutoArrayHashMapUnmanaged(*const emit.CodeUnit, void) = .empty,
    seen: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    tmap: std.AutoArrayHashMapUnmanaged(TypeId, void) = .empty,
    smap: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    recs: std.ArrayList(Rec) = .empty,

    fn deinit(self: *Encoder) void {
        self.units.deinit(self.alloc);
        self.seen.deinit(self.alloc);
        self.tmap.deinit(self.alloc);
        self.smap.deinit(self.alloc);
        self.recs.deinit(self.alloc);
    }
    fn chargeWork(self: *Encoder, cost: u64) !void {
        self.work +|= cost;
        if (self.work > self.fuel_limit) return error.FuelExhausted;
    }
    fn addUnit(self: *Encoder, u: *const emit.CodeUnit) !u32 {
        if (u.root_src.len == 0 or u.fns.len == 0 or u.has_ext_bindings) return error.MalformedGraph;
        if (self.units.getIndex(u)) |idx| return @intCast(idx);
        var cost: u64 = 1 + u.root_src.len / 8 + u.env_graph.len / 8 + u.imports.len;
        for (u.imports) |imp| cost +|= 1 + imp.src.len / 8;
        try self.chargeWork(cost);
        if (u.expected) |et| _ = try self.addType(et, 0);
        return @intCast((try self.units.getOrPut(self.alloc, u)).index);
    }
    fn addType(self: *Encoder, id: TypeId, depth: usize) !u32 {
        if ((id == ty.HANDLE and !self.allow_handles) or depth > MAX_DEPTH) return error.MalformedGraph;
        if (self.tmap.getIndex(id)) |idx| return @intCast(idx);
        const d = self.m.rt.types.descs.items[id];
        try self.chargeWork(1 + d.fields.len);
        if (ty.hasInner(d)) _ = try self.addType(d.inner, depth + 1);
        for (d.fields) |f| _ = try self.addType(f.ty, depth + 1);
        return @intCast((try self.tmap.getOrPut(self.alloc, id)).index);
    }
    fn visit(self: *Encoder, comptime enc: bool, slot: *u64, t: TypeId) !void {
        if (t == ty.HANDLE) return if (self.allow_handles) {} else error.MalformedGraph;
        if (self.m.rt.types.isRef(t)) {
            if (slot.* == 0) return;
            if (elu.hostId(slot.*) != null) return error.UnserializableValue;
            if (enc) slot.* = (self.seen.getIndex(slot.*) orelse return error.MalformedGraph) + 1 else _ = try self.seen.getOrPut(self.alloc, slot.*);
        } else if (t == ty.SYMBOL) {
            if (slot.* >= self.m.rt.symbols.items.len) return error.MalformedGraph;
            const sid: u32 = @intCast(slot.*);
            if (enc) slot.* = self.smap.getIndex(sid).? else _ = try self.smap.getOrPut(self.alloc, sid);
        }
    }
    fn walkObj(self: *Encoder, comptime enc: bool, oty: TypeId, length: u32, pay: [*]u8) !void {
        const cb = struct {
            fn f(e: *Encoder, sl: *u64, st: TypeId) !void {
                try e.visit(enc, sl, st);
            }
        }.f;
        try self.m.rt.types.forEachSlot(.all, oty, length, pay, self, cb);
    }
    fn discover(self: *Encoder) !void {
        const types = &self.m.rt.types;
        var wi: usize = 0;
        while (wi < self.seen.count()) : (wi += 1) {
            const ptr = self.seen.keys()[wi];
            const h = heap.Arena.hdr(ptr);
            _ = try self.addType(h.ty, 0);
            if (types.descs.items[h.ty].kind == .fn_type) {
                const fp: *const emit.Fn = @ptrFromInt(heap.Arena.slots(ptr)[0]);
                const caps = heap.Arena.slots(ptr)[1 .. 1 + h.length];
                try self.chargeWork(1 + caps.len);
                for (fp.captures, 0..) |ct, ci| {
                    var v = caps[ci];
                    try self.visit(false, &v, ct);
                }
                try self.recs.append(self.alloc, .{ .obj_ty = h.ty, .length = h.length, .payload = std.mem.sliceAsBytes(caps), .unit_idx = try self.addUnit(fp.unit), .fn_idx = fp.fn_idx });
            } else {
                const pay = heap.Arena.payload(h);
                const plen = types.payloadLen(h.ty, h.length);
                try self.chargeWork(1 + plen / 8);
                if (h.ty == ty.ANY) _ = try self.addType(h.length, 0);
                try self.recs.append(self.alloc, .{ .obj_ty = h.ty, .length = h.length, .payload = pay[0..plen] });
                try self.walkObj(false, h.ty, h.length, pay);
            }
        }
    }
    fn writeBody(self: *Encoder, out: *std.ArrayList(u8)) !void {
        const types = &self.m.rt.types;
        for (self.tmap.keys()) |tid| {
            const d = types.descs.items[tid];
            try self.chargeWork(1 + d.fields.len);
            try putVal(out, self.alloc, [3]u32{ @bitCast(TypeWord{ .kind = @backingInt(d.kind), .signed = d.signed, .bits = d.bits }), if (ty.hasInner(d)) @intCast(self.tmap.getIndex(d.inner).?) else 0, @intCast(d.fields.len) });
            for (d.fields) |f| {
                try putVal(out, self.alloc, @as(u32, @intCast(self.tmap.getIndex(f.ty).?)));
                try putSlice(out, self.alloc, f.name);
            }
        }
        for (self.smap.keys()) |sid| {
            const s = self.m.rt.symbols.items[sid];
            try self.chargeWork(1 + s.len / 8);
            try putSlice(out, self.alloc, s);
        }
        for (self.units.keys()) |u| {
            try self.chargeWork(1 + u.root_src.len / 8 + u.env_graph.len / 8);
            try putVal(out, self.alloc, [2]u32{ if (u.expected) |et| @intCast(self.tmap.getIndex(et).?) else std.math.maxInt(u32), @intCast(u.imports.len) });
            try putSlice(out, self.alloc, u.root_src);
            try putSlice(out, self.alloc, u.env_graph);
            for (u.imports) |imp| {
                try self.chargeWork(1 + imp.src.len / 8);
                try putSlice(out, self.alloc, imp.space);
                try putSlice(out, self.alloc, imp.name);
                try putSlice(out, self.alloc, imp.src);
            }
        }
        for (self.recs.items) |r| {
            try self.chargeWork(1 + r.payload.len / 8);
            const is_fn = types.descs.items[r.obj_ty].kind == .fn_type;
            try putVal(out, self.alloc, [3]u32{ @intCast(self.tmap.getIndex(r.obj_ty).?), if (is_fn) r.unit_idx else if (r.obj_ty == ty.ANY) @intCast(self.tmap.getIndex(r.length).?) else r.length, @intCast(r.payload.len + if (is_fn) @as(usize, 4) else 0) });
            if (is_fn) try putVal(out, self.alloc, r.fn_idx);
            const off = out.items.len;
            try out.appendSlice(self.alloc, r.payload);
            if (is_fn) {
                for (self.units.keys()[r.unit_idx].fns[r.fn_idx].captures, 0..) |ct, ci| {
                    var v = std.mem.readInt(u64, out.items[off + ci * 8 ..][0..8], .little);
                    try self.visit(true, &v, ct);
                    std.mem.writeInt(u64, out.items[off + ci * 8 ..][0..8], v, .little);
                }
            } else try self.walkObj(true, r.obj_ty, r.length, out.items.ptr + off);
        }
    }
};

fn readHdr(bytes: []const u8, pos: *usize, expected_kind: u8) !Hdr {
    const hdr = try readVal(Hdr, bytes, pos);
    if (!std.mem.eql(u8, &hdr.magic, MAGIC) or hdr.ver != VERSION or hdr.kind != expected_kind) return error.MalformedGraph;
    if (expected_kind == 0) {
        if (hdr.rty_or_handles >= hdr.ntypes or hdr.nframes != 0 or hdr.nslots != 0) return error.MalformedGraph;
    } else {
        if (hdr.nframes == 0 or hdr.nframes > mach.MAX_FRAME_DEPTH or hdr.rty_or_handles > mach.MAX_HANDLES or hdr.nunits == 0) return error.MalformedGraph;
    }
    const min_bytes = @as(u64, hdr.nframes) * @sizeOf(FrameRec) +| @as(u64, hdr.nslots) * 8 +| @as(u64, hdr.ntypes) * 12 +| @as(u64, hdr.nsyms) * 4 +| @as(u64, hdr.nunits) * 16 +| @as(u64, hdr.nrecs) * 12 +| (if (expected_kind == 1) @as(u64, hdr.rty_or_handles) * 8 else 0);
    if (min_bytes > bytes.len - pos.*) return error.MalformedGraph;
    return hdr;
}

fn readTypesAndSyms(alloc: std.mem.Allocator, rt: *elu.Runtime, payer: ?*mach.Machine, bytes: []const u8, pos: *usize, ntypes: u32, nsyms: u32, allow_handles: bool) !struct { tmap: []TypeId, smap: []u32 } {
    const types = &rt.types;
    const tmap = try alloc.alloc(TypeId, ntypes);
    errdefer alloc.free(tmap);
    const depths = try alloc.alloc(u8, ntypes);
    defer alloc.free(depths);
    for (0..ntypes) |i| {
        const th = try readVal([3]u32, bytes, pos);
        const tw: TypeWord = @bitCast(th[0]);
        if (tw.kind > @backingInt(ty.Kind.opt) or th[2] > 32) return error.MalformedGraph;
        if (payer) |pm| try pm.chargeFuel(1 + th[2]);
        var fbuf: [32]ty.Field = undefined;
        var max_d: u8 = 0;
        for (0..th[2]) |fi| {
            const ft = try readVal(u32, bytes, pos);
            if (ft >= i) return error.MalformedGraph;
            max_d = @max(max_d, depths[ft]);
            fbuf[fi] = .{ .name = try readSlice(bytes, pos), .ty = tmap[ft] };
        }
        const k: ty.Kind = @fromBackingInt(@intCast(tw.kind));
        if ((k == .node and th[2] == 0) or k == .fn_type or k == .opt) {
            if (th[1] >= i) return error.MalformedGraph;
            max_d = @max(max_d, depths[th[1]]);
        }
        if (max_d + 1 > MAX_DEPTH) return error.MalformedGraph;
        depths[i] = max_d + 1;
        tmap[i] = switch (k) {
            .unit => ty.UNIT,
            .bool => ty.BOOL,
            .symbol => ty.SYMBOL,
            .text => ty.TEXT,
            .never => ty.NEVER,
            .any => ty.ANY,
            .handle => if (allow_handles) ty.HANDLE else return error.MalformedGraph,
            .int => types.internInt(tw.signed, tw.bits) catch return error.MalformedGraph,
            .float => if (tw.bits == 32) ty.F32 else if (tw.bits == 64) ty.F64 else return error.MalformedGraph,
            .node => if (th[2] == 0) try types.internNode(tmap[th[1]]) else try types.intern(.node, fbuf[0..th[2]], ty.UNIT),
            .fn_type => try types.intern(.fn_type, fbuf[0..th[2]], tmap[th[1]]),
            .opt => try types.internOpt(tmap[th[1]]),
        };
    }
    const smap = try alloc.alloc(u32, nsyms);
    errdefer alloc.free(smap);
    for (0..nsyms) |i| {
        const sym = try readSlice(bytes, pos);
        if (payer) |pm| try pm.chargeFuel(1 + sym.len / 8);
        smap[i] = try rt.internSymbol(sym);
    }
    return .{ .tmap = tmap, .smap = smap };
}

fn readUnits(alloc: std.mem.Allocator, rt: *elu.Runtime, payer: ?*mach.Machine, tmap: []const TypeId, bytes: []const u8, pos: *usize, nunits: u32, max_bytes: usize) ![]*emit.CodeUnit {
    if (nunits > 64) return error.MalformedGraph;
    const units = try alloc.alloc(*emit.CodeUnit, nunits);
    var done: usize = 0;
    var rem = max_bytes;
    errdefer {
        for (units[0..done]) |u| u.release();
        alloc.free(units);
    }
    for (0..nunits) |i| {
        const uh = try readVal([2]u32, bytes, pos);
        if (uh[1] > 64) return error.MalformedGraph;
        const exp: ?TypeId = if (uh[0] == std.math.maxInt(u32)) null else if (uh[0] < tmap.len) tmap[uh[0]] else return error.MalformedGraph;
        const src = try readSlice(bytes, pos);
        const env_g = try readSlice(bytes, pos);
        if (!std.unicode.utf8ValidateSlice(src)) return error.MalformedGraph;
        const imps = try alloc.alloc(emit.Import, uh[1]);
        defer alloc.free(imps);
        var cost: u64 = 10 + src.len / 8 + env_g.len / 8;
        for (0..uh[1]) |ii| {
            imps[ii] = .{ .space = try readSlice(bytes, pos), .name = try readSlice(bytes, pos), .src = try readSlice(bytes, pos) };
            if (!std.unicode.utf8ValidateSlice(imps[ii].src)) return error.MalformedGraph;
            cost +|= 1 + imps[ii].src.len / 8;
        }
        if (payer) |pm| try pm.chargeFuel(cost);
        units[i] = (comp.compileWithGrants(rt, alloc, src, exp, &.{}, 0, if (env_g.len > 0) .{ .graph = env_g } else .none, imps, rem) catch |e| return if (e == error.OutOfMemory) error.MemoryExhausted else error.MalformedGraph).unit;
        rem -|= units[i].byteSize();
        done += 1;
    }
    return units;
}
fn freeUnits(alloc: std.mem.Allocator, units: []*emit.CodeUnit) void {
    for (units) |u| u.release();
    alloc.free(units);
}

pub fn peekRootType(rt: *elu.Runtime, alloc: std.mem.Allocator, bytes: []const u8) !TypeId {
    var pos: usize = 0;
    const hdr = try readHdr(bytes, &pos, 0);
    const ts = try readTypesAndSyms(alloc, rt, null, bytes, &pos, hdr.ntypes, 0, false);
    defer {
        alloc.free(ts.tmap);
        alloc.free(ts.smap);
    }
    return ts.tmap[hdr.rty_or_handles];
}

fn readRecs(alloc: std.mem.Allocator, payer: *mach.Machine, dst_m: *mach.Machine, units: []const *emit.CodeUnit, bytes: []const u8, pos: *usize, nrecs: u32, tmap: []const TypeId, smap: []const u32) ![]u64 {
    const types = &dst_m.rt.types;
    const ptrs = try alloc.alloc(u64, nrecs);
    errdefer alloc.free(ptrs);
    @memset(ptrs, 0);
    const pays = try alloc.alloc([]const u8, nrecs);
    defer alloc.free(pays);
    const root_mark = dst_m.temp_roots.items.len;
    defer dst_m.popRoots(root_mark);
    const zeroes: [emit.MAX_ARITY]u64 = @splat(0);

    for (0..nrecs) |i| {
        const rh = try readVal([3]u32, bytes, pos);
        if (rh[0] >= tmap.len) return error.MalformedGraph;
        const oty = tmap[rh[0]];
        if (!types.isRef(oty)) return error.MalformedGraph;
        const od = types.descs.items[oty];
        if (od.kind == .opt and !types.isBoxedOpt(oty)) return error.MalformedGraph;
        const raw = try readBytes(bytes, pos, rh[2]);
        try payer.chargeFuel(1 + raw.len / 8);
        if (od.kind == .fn_type) {
            if (rh[1] >= units.len or raw.len < 4) return error.MalformedGraph;
            const fidx = std.mem.readInt(u32, raw[0..4], .little);
            if (fidx >= units[rh[1]].fns.len) return error.MalformedGraph;
            const fp = units[rh[1]].fns[fidx];
            if (fp.sig != oty or raw.len - 4 != fp.captures.len * 8) return error.MalformedGraph;
            ptrs[i] = try dst_m.allocClosure(fp, zeroes[0..fp.captures.len]);
            pays[i] = raw[4..];
        } else {
            if (od.kind == .node and od.fields.len > 0 and rh[1] != od.fields.len) return error.MalformedGraph;
            if (od.kind == .opt and rh[1] != 0) return error.MalformedGraph;
            const olen = if (oty == ty.ANY) (if (rh[1] < tmap.len) tmap[rh[1]] else return error.MalformedGraph) else rh[1];
            if (rh[2] != types.payloadLen(oty, olen) or (oty == ty.TEXT and !std.unicode.utf8ValidateSlice(raw))) return error.MalformedGraph;
            ptrs[i] = @intFromPtr(try dst_m.allocObj(oty, olen, rh[2]));
            pays[i] = raw;
        }
        _ = try dst_m.pushRoot(&ptrs[i], oty);
    }

    const DecCtx = struct { types: *const ty.Table, ptrs: []const u64, smap: []const u32 };
    const decCb = struct {
        fn f(c: DecCtx, sl: *u64, st: TypeId) !void {
            try decodeVal(c.types, c.ptrs, c.smap, sl, st, false);
        }
    }.f;
    const dctx: DecCtx = .{ .types = types, .ptrs = ptrs, .smap = smap };
    for (0..nrecs) |i| {
        const h = heap.Arena.hdr(ptrs[i]);
        if (types.descs.items[h.ty].kind == .fn_type) {
            const fp: *const emit.Fn = @ptrFromInt(heap.Arena.slots(ptrs[i])[0]);
            const csl = heap.Arena.slots(ptrs[i])[1 .. 1 + fp.captures.len];
            for (fp.captures, 0..) |ct, ci| {
                var v = std.mem.readInt(u64, pays[i][ci * 8 ..][0..8], .little);
                try decodeVal(types, ptrs, smap, &v, ct, false);
                csl[ci] = v;
            }
        } else {
            const pay = heap.Arena.payload(h);
            @memcpy(pay[0..pays[i].len], pays[i]);
            if (types.isVec(h.ty) and types.descs.items[h.ty].inner == ty.BOOL) {
                const rem: u3 = @intCast(h.length & 7);
                if (rem != 0 and (pay[pays[i].len - 1] >> rem) != 0) return error.MalformedGraph;
            }
            try types.forEachSlot(.all, h.ty, h.length, pay, dctx, decCb);
        }
    }
    return ptrs;
}

pub fn view(alloc: std.mem.Allocator, m: *const mach.Machine, root: mach.Value) ![]u8 {
    return viewWithFuel(alloc, m, root, std.math.maxInt(u64), null);
}
pub fn viewWithFuel(alloc: std.mem.Allocator, m: *const mach.Machine, root: mach.Value, fuel_limit: u64, work_out: ?*u64) ![]u8 {
    var enc: Encoder = .{ .alloc = alloc, .m = m, .fuel_limit = fuel_limit };
    defer enc.deinit();
    const rty_idx = try enc.addType(root.ty, 0);
    var rval = root.bits;
    try enc.visit(false, &rval, root.ty);
    try enc.discover();
    try enc.visit(true, &rval, root.ty);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try putVal(&out, alloc, Hdr{ .magic = MAGIC.*, .ver = VERSION, .kind = 0, .ntypes = @intCast(enc.tmap.count()), .nsyms = @intCast(enc.smap.count()), .nunits = @intCast(enc.units.count()), .nrecs = @intCast(enc.recs.items.len), .rty_or_handles = rty_idx, .rval = rval });
    try enc.writeBody(&out);
    if (work_out) |wo| wo.* = enc.work;
    return out.toOwnedSlice(alloc);
}

pub fn restore(alloc: std.mem.Allocator, dst_m: *mach.Machine, bytes: []const u8) !mach.Value {
    const mm = dst_m.rt.mark();
    errdefer dst_m.rt.rollback(mm);
    var pos: usize = 0;
    const hdr = try readHdr(bytes, &pos, 0);
    const ts = try readTypesAndSyms(alloc, dst_m.rt, dst_m, bytes, &pos, hdr.ntypes, hdr.nsyms, false);
    defer {
        alloc.free(ts.tmap);
        alloc.free(ts.smap);
    }
    const units = try readUnits(alloc, dst_m.rt, dst_m, ts.tmap, bytes, &pos, hdr.nunits, @intCast(dst_m.allowance.bytes -| dst_m.memUsed()));
    defer freeUnits(alloc, units);
    const ptrs = try readRecs(alloc, dst_m, dst_m, units, bytes, &pos, hdr.nrecs, ts.tmap, ts.smap);
    defer alloc.free(ptrs);
    if (pos != bytes.len) return error.MalformedGraph;
    var rv = hdr.rval;
    try decodeVal(&dst_m.rt.types, ptrs, ts.smap, &rv, ts.tmap[hdr.rty_or_handles], false);
    return .{ .ty = ts.tmap[hdr.rty_or_handles], .bits = rv };
}

pub fn viewMachine(alloc: std.mem.Allocator, ch: *const mach.Machine) ![]u8 {
    return viewMachineInner(alloc, ch, std.math.maxInt(u64), 0, null);
}
pub fn viewMachineWithFuel(alloc: std.mem.Allocator, ch: *const mach.Machine, fuel_limit: u64, work_out: ?*u64) ![]u8 {
    return viewMachineInner(alloc, ch, fuel_limit, 0, work_out);
}

fn viewMachineInner(alloc: std.mem.Allocator, ch: *const mach.Machine, fuel_limit: u64, depth: usize, work_out: ?*u64) anyerror![]u8 {
    if (ch.grants != 0 or ch.state != .ready) return error.UnserializableValue;
    if (depth > MAX_CHILD_DEPTH or ch.frames.items.len == 0) return error.MalformedGraph;
    var enc: Encoder = .{ .alloc = alloc, .m = ch, .allow_handles = true, .fuel_limit = fuel_limit };
    defer enc.deinit();
    if (ch.entry_unit) |eu| _ = try enc.addUnit(eu);

    const child_snaps = try alloc.alloc([]u8, ch.handles.items.len);
    @memset(child_snaps, &.{});
    defer {
        for (child_snaps) |cs| if (cs.len > 0) alloc.free(cs);
        alloc.free(child_snaps);
    }
    for (ch.handles.items, 0..) |sl, i| {
        var sub_work: u64 = 0;
        child_snaps[i] = switch (sl.kind) {
            .empty => &.{},
            .host => return error.UnserializableValue,
            .child => |sub| try viewMachineInner(alloc, sub, fuel_limit -| enc.work, depth + 1, &sub_work),
        };
        try enc.chargeWork(1 + sub_work);
    }

    const fbuf = try alloc.alloc(FrameRec, ch.frames.items.len);
    defer alloc.free(fbuf);
    const svals = try alloc.dupe(u64, ch.slots.items);
    defer alloc.free(svals);
    for (ch.frames.items, 0..) |fr, fi| {
        const ui = try enc.addUnit(fr.func.unit);
        const yi = fr.func.yieldIdx(fr.resume_off) orelse return error.MalformedGraph;
        const yp = fr.func.yields[yi];
        const is_top = fi + 1 == ch.frames.items.len;
        if (fr.closure != 0) {
            var c = fr.closure;
            try enc.visit(false, &c, fr.func.sig);
        }
        for (fr.func.slots, 0..) |st, si| {
            const is_init = (is_top and yp.kind == .call and yp.ret_slot == si) or ((yp.init_slots & (@as(u256, 1) << @intCast(si))) != 0);
            if (!is_init) {
                svals[fr.slots_off + si] = 0;
                continue;
            }
            try enc.visit(false, &svals[fr.slots_off + si], st);
        }
        fbuf[fi] = .{ .unit_idx = ui, .fn_idx = fr.func.fn_idx, .yield_idx = yi, .slots_off = fr.slots_off, .ret_slot = fr.ret_slot, .closure_ref = if (fr.closure == 0) mach.NONE_SLOT else @intCast(enc.seen.getIndex(fr.closure).?) };
    }
    try enc.discover();
    for (ch.frames.items, 0..) |fr, fi| {
        const yp = fr.func.yields[fbuf[fi].yield_idx];
        const is_top = fi + 1 == ch.frames.items.len;
        for (fr.func.slots, 0..) |st, si| {
            const is_init = (is_top and yp.kind == .call and yp.ret_slot == si) or ((yp.init_slots & (@as(u256, 1) << @intCast(si))) != 0);
            if (is_init) try enc.visit(true, &svals[fr.slots_off + si], st);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try putVal(&out, alloc, Hdr{ .magic = MAGIC.*, .ver = VERSION, .kind = 1, .ntypes = @intCast(enc.tmap.count()), .nsyms = @intCast(enc.smap.count()), .nunits = @intCast(enc.units.count()), .nrecs = @intCast(enc.recs.items.len), .nframes = @intCast(fbuf.len), .nslots = @intCast(svals.len), .rty_or_handles = @intCast(ch.handles.items.len), .fuel_left = ch.allowance.fuel, .bytes_limit = ch.allowance.bytes });
    try out.appendSlice(alloc, std.mem.sliceAsBytes(fbuf));
    try out.appendSlice(alloc, std.mem.sliceAsBytes(svals));
    try enc.writeBody(&out);
    for (ch.handles.items, 0..) |sl, i| {
        try putVal(&out, alloc, [2]u32{ sl.gen, @intCast(child_snaps[i].len) });
        try out.appendSlice(alloc, child_snaps[i]);
    }
    if (work_out) |wo| wo.* = enc.work;
    return out.toOwnedSlice(alloc);
}

fn restoreMachineNode(alloc: std.mem.Allocator, root_parent: *mach.Machine, bytes: []const u8, depth: usize, total_fuel: *u64, total_bytes: *u64) anyerror!*mach.Machine {
    if (depth > MAX_CHILD_DEPTH) return error.MalformedGraph;
    const types = &root_parent.rt.types;
    var pos: usize = 0;
    const hdr = try readHdr(bytes, &pos, 1);
    const nf = total_fuel.* +| hdr.fuel_left;
    const nb = total_bytes.* +| hdr.bytes_limit;
    if (nf > root_parent.allowance.fuel or root_parent.memUsed() +| nb > root_parent.allowance.bytes) return error.InsufficientAllowance;
    total_fuel.* = nf;
    total_bytes.* = nb;

    const frame_bytes = try readBytes(bytes, &pos, @as(u64, hdr.nframes) * @sizeOf(FrameRec));
    const slot_bytes = try readBytes(bytes, &pos, @as(u64, hdr.nslots) * 8);
    const ts = try readTypesAndSyms(alloc, root_parent.rt, root_parent, bytes, &pos, hdr.ntypes, hdr.nsyms, true);
    defer {
        alloc.free(ts.tmap);
        alloc.free(ts.smap);
    }
    const units = try readUnits(alloc, root_parent.rt, root_parent, ts.tmap, bytes, &pos, hdr.nunits, @intCast(hdr.bytes_limit));
    defer freeUnits(alloc, units);

    const ch = try mach.Machine.initEmpty(root_parent.rt, .{ .fuel = hdr.fuel_left, .bytes = hdr.bytes_limit }, 0);
    errdefer ch.close();
    ch.entry_unit = units[0];
    const ptrs = try readRecs(alloc, root_parent, ch, units, bytes, &pos, hdr.nrecs, ts.tmap, ts.smap);
    defer alloc.free(ptrs);

    ch.slots.resize(ch.allocator(), hdr.nslots) catch return error.MemoryExhausted;
    for (0..hdr.nslots) |si| ch.slots.items[si] = std.mem.readInt(u64, slot_bytes[si * 8 ..][0..8], .little);
    var expected_off: u32 = 0;
    var prev_yi: u32 = 0;
    for (0..hdr.nframes) |fi| {
        const fr = std.mem.bytesToValue(FrameRec, frame_bytes[fi * @sizeOf(FrameRec) ..][0..@sizeOf(FrameRec)]);
        if (fr.unit_idx >= units.len or fr.fn_idx >= units[fr.unit_idx].fns.len) return error.MalformedGraph;
        const fp = units[fr.unit_idx].fns[fr.fn_idx];
        if (fr.yield_idx >= fp.yields.len or fr.slots_off != expected_off or fp.slots.len > hdr.nslots - fr.slots_off) return error.MalformedGraph;
        const yp = fp.yields[fr.yield_idx];
        const is_top = fi + 1 == hdr.nframes;
        if (!is_top and yp.kind != .call) return error.MalformedGraph;
        expected_off += @intCast(fp.slots.len);
        if (fi == 0) {
            if (fr.ret_slot != mach.NONE_SLOT) return error.MalformedGraph;
        } else if (fr.ret_slot != mach.NONE_SLOT) {
            const prev = ch.frames.items[fi - 1];
            const prev_yp = prev.func.yields[prev_yi];
            if (prev_yp.ret_slot >= prev.func.slots.len or fr.ret_slot != prev.slots_off + prev_yp.ret_slot or prev.func.slots[prev_yp.ret_slot] != types.descs.items[fp.sig].inner) return error.MalformedGraph;
        }
        prev_yi = fr.yield_idx;
        var clos: u64 = 0;
        if (fr.closure_ref != mach.NONE_SLOT) {
            clos = @as(u64, fr.closure_ref) + 1;
            try resolveTypedRef(types, ptrs, &clos, fp.sig, false);
            if (heap.Arena.hdr(clos).length != fp.captures.len or heap.Arena.slots(clos)[0] != @intFromPtr(fp)) return error.MalformedGraph;
        } else if (fp.captures.len > 0) return error.MalformedGraph;
        for (fp.slots, 0..) |st, si| {
            const idx = fr.slots_off + si;
            const is_init = (is_top and yp.kind == .call and yp.ret_slot == si) or ((yp.init_slots & (@as(u256, 1) << @intCast(si))) != 0);
            if (!is_init) {
                ch.slots.items[idx] = 0;
                continue;
            }
            const is_live = (is_top and yp.kind == .call and yp.ret_slot == si) or ((yp.live_refs & (@as(u256, 1) << @intCast(si))) != 0);
            if (types.isRef(st) and !is_live and types.descs.items[st].kind != .opt) ch.slots.items[idx] = 0 else try decodeVal(types, ptrs, ts.smap, &ch.slots.items[idx], st, !is_live);
        }
        ch.frames.append(ch.allocator(), .{ .func = fp, .closure = clos, .resume_off = yp.off, .slots_off = fr.slots_off, .ret_slot = fr.ret_slot }) catch return error.MemoryExhausted;
    }
    if (expected_off != hdr.nslots) return error.MalformedGraph;
    for (units) |u| try ch.retainUnit(u);
    if (hdr.rty_or_handles > 0) {
        ch.handles.ensureTotalCapacity(ch.allocator(), hdr.rty_or_handles) catch return error.MemoryExhausted;
        for (0..hdr.rty_or_handles) |_| {
            const hh = try readVal([2]u32, bytes, &pos);
            if (hh[0] == 0) return error.MalformedGraph;
            const cbytes = try readBytes(bytes, &pos, hh[1]);
            if (hh[1] == 0) ch.handles.appendAssumeCapacity(.{ .gen = hh[0], .kind = .empty }) else {
                const sub = try restoreMachineNode(alloc, root_parent, cbytes, depth + 1, total_fuel, total_bytes);
                ch.handles.appendAssumeCapacity(.{ .gen = hh[0], .kind = .{ .child = sub } });
            }
        }
    }
    if (pos != bytes.len) return error.MalformedGraph;
    return ch;
}

pub fn restoreMachine(alloc: std.mem.Allocator, parent: *mach.Machine, bytes: []const u8) !u64 {
    var tx = parent.beginMetaTx();
    defer tx.rollback();
    if (parent.settleSlice()) return error.FuelExhausted;
    var total_fuel: u64 = 0;
    var total_bytes: u64 = 0;
    const ch = try restoreMachineNode(alloc, parent, bytes, 0, &total_fuel, &total_bytes);
    errdefer ch.close();
    try tx.charge();
    const cid = try parent.attachChildTree(ch, total_fuel, total_bytes);
    tx.committed = true;
    return cid;
}
