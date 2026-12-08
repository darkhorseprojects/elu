const std = @import("std");
const ty = @import("type.zig");
const emit = @import("emit.zig");
const heap = @import("heap.zig");
const mach = @import("machine.zig");
const comp = @import("compile.zig");

const TypeId = ty.TypeId;
const MAGIC = "ELUG";
const MACH_MAGIC = "ELUM";
const VERSION: u32 = 3;
const MACH_VER: u32 = 1;
const Rec = struct { obj_ty: TypeId, length: u32, payload: []const u8, rel_idx: u32 = 0 };
const Hdr = extern struct { magic: [4]u8, ver: u32, ntypes: u32, nsyms: u32, nrecs: u32, rty_idx: u32, rval: u64 };
const MachHdr = extern struct { magic: [4]u8, ver: u32, fuel_left: u64, bytes_limit: u64, root_src_len: u32, nframes: u32, nslots: u32, ntypes: u32, nsyms: u32, nrecs: u32 };
const FrameRec = extern struct { rel_idx: u32, yield_idx: u32, slots_off: u32, ret_slot: u32, closure_ref: u32 };
const TypeWord = packed struct(u32) { kind: u8, signed: bool, _p0: u7 = 0, bits: u8, _p1: u8 = 0 };

fn readVal(comptime T: type, bytes: []const u8, pos: *usize) !T {
    if (pos.* + @sizeOf(T) > bytes.len) return error.MalformedGraph;
    const v = std.mem.bytesToValue(T, bytes[pos.*..][0..@sizeOf(T)]);
    pos.* += @sizeOf(T);
    return v;
}
fn symDecCb(smap: []const u32, slot: *u64, _: TypeId) !void {
    if (slot.* >= smap.len) return error.MalformedGraph;
    slot.* = smap[@intCast(slot.*)];
}
fn resolveTypedRef(types: *const ty.Table, ptrs: []const u64, slot: *u64, expected_ty: TypeId, allow_null: bool) !void {
    if (slot.* == 0) return if (allow_null or types.descs.items[expected_ty].kind == .opt) {} else error.MalformedGraph;
    if (slot.* > ptrs.len) return error.MalformedGraph;
    const p = ptrs[@intCast(slot.* - 1)];
    const actual = heap.Arena.hdr(p).ty;
    const ed = types.descs.items[expected_ty];
    const ok = if (ed.kind == .opt) (if (types.isRef(ed.inner)) actual == ed.inner else actual == expected_ty) else actual == expected_ty;
    if (!ok) return error.MalformedGraph;
    slot.* = p;
}
fn idxOf(comptime T: type, hay: []const T, needle: T) u32 {
    return @intCast(std.mem.indexOfScalar(T, hay, needle).?);
}
fn decodeVal(types: *const ty.Table, ptrs: []const u64, smap: []const u32, slot: *u64, t: TypeId, allow_null: bool) !void {
    if (types.isRef(t)) try resolveTypedRef(types, ptrs, slot, t, allow_null) else if (t == ty.SYMBOL) try symDecCb(smap, slot, ty.SYMBOL);
}

const Encoder = struct {
    gpa: std.mem.Allocator,
    m: *const mach.Machine,
    recs: std.ArrayList(Rec) = .empty,
    seen: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    wl: std.ArrayList(u64) = .empty,
    tlist: std.ArrayList(TypeId) = .empty,
    slist: std.ArrayList(u32) = .empty,

    fn deinit(self: *Encoder) void {
        self.recs.deinit(self.gpa);
        self.seen.deinit(self.gpa);
        self.wl.deinit(self.gpa);
        self.tlist.deinit(self.gpa);
        self.slist.deinit(self.gpa);
    }
    fn addType(self: *Encoder, id: TypeId) !u32 {
        if (std.mem.indexOfScalar(TypeId, self.tlist.items, id)) |idx| return @intCast(idx);
        const d = self.m.rt.types.descs.items[id];
        if ((d.kind == .node and d.fields.len == 0) or d.kind == .fn_type or d.kind == .opt) _ = try self.addType(d.inner);
        for (d.fields) |f| _ = try self.addType(f.ty);
        const idx: u32 = @intCast(self.tlist.items.len);
        try self.tlist.append(self.gpa, id);
        return idx;
    }
    fn discCb(self: *Encoder, slot: *u64, _: TypeId) !void {
        if (slot.* == 0 or self.seen.contains(slot.*)) return;
        if ((slot.* & 0x8000_0000_0000_0000) != 0) return error.MalformedGraph;
        try self.seen.put(self.gpa, slot.*, @intCast(self.seen.count()));
        try self.wl.append(self.gpa, slot.*);
    }
    fn symAddCb(self: *Encoder, slot: *u64, _: TypeId) !void {
        const sid: u32 = @intCast(slot.*);
        if (std.mem.indexOfScalar(u32, self.slist.items, sid) == null) try self.slist.append(self.gpa, sid);
    }
    fn encodeRef(self: *const Encoder, slot: *u64, _: TypeId) !void {
        if (slot.* == 0) return;
        slot.* = (self.seen.get(slot.*) orelse return error.MalformedGraph) + 1;
    }
    fn symEncCb(self: *const Encoder, slot: *u64, _: TypeId) !void {
        slot.* = idxOf(u32, self.slist.items, @intCast(slot.*));
    }
    fn visitVal(self: *Encoder, comptime enc_mode: bool, slot: *u64, t: TypeId) !void {
        if (self.m.rt.types.isRef(t)) {
            if (enc_mode) try self.encodeRef(slot, t) else if (slot.* != 0) try self.discCb(slot, t);
        } else if (t == ty.SYMBOL) {
            if (enc_mode) try self.symEncCb(slot, t) else try self.symAddCb(slot, t);
        }
    }
    fn discover(self: *Encoder, root_fn: ?*const emit.Fn) !void {
        const types = &self.m.rt.types;
        var wi: usize = 0;
        while (wi < self.wl.items.len) : (wi += 1) {
            const ptr = self.wl.items[wi];
            const h = heap.Arena.hdr(ptr);
            const d = types.descs.items[h.ty];
            _ = try self.addType(h.ty);
            if (d.kind == .fn_type) {
                const fp: *const emit.Fn = @ptrFromInt(heap.Arena.slots(ptr)[0]);
                if (root_fn) |rf| {
                    if (fp.slab_fns.ptr != rf.slab_fns.ptr or fp.fn_idx > rf.fn_idx) return error.MalformedGraph;
                    const caps = heap.Arena.slots(ptr)[1 .. 1 + h.length];
                    for (fp.captures, 0..) |ct, ci| {
                        var v = caps[ci];
                        try self.visitVal(false, &v, ct);
                    }
                    try self.recs.append(self.gpa, .{ .obj_ty = h.ty, .length = h.length, .payload = std.mem.sliceAsBytes(caps), .rel_idx = rf.fn_idx - fp.fn_idx });
                } else {
                    if (h.length != 0) return error.MalformedGraph;
                    try self.recs.append(self.gpa, .{ .obj_ty = h.ty, .length = 0, .payload = fp.src });
                }
                continue;
            }
            const pay = heap.Arena.payload(h);
            if (h.ty == ty.ANY) _ = try self.addType(h.length);
            try self.recs.append(self.gpa, .{ .obj_ty = h.ty, .length = h.length, .payload = pay[0..types.payloadLen(h.ty, h.length)] });
            try types.forEachSlot(.ref, h.ty, h.length, pay, self, discCb);
            try types.forEachSlot(.sym, h.ty, h.length, pay, self, symAddCb);
        }
    }
    fn writeBody(self: *const Encoder, root_fn: ?*const emit.Fn, out: *std.ArrayList(u8)) !void {
        const types = &self.m.rt.types;
        for (self.tlist.items) |tid| {
            const d = types.descs.items[tid];
            const has_inner = (d.kind == .node and d.fields.len == 0) or d.kind == .fn_type or d.kind == .opt;
            const tw: TypeWord = .{ .kind = @backingInt(d.kind), .signed = d.signed, .bits = d.bits };
            const th = [3]u32{ @bitCast(tw), if (has_inner) idxOf(TypeId, self.tlist.items, d.inner) else 0, @intCast(d.fields.len) };
            try out.appendSlice(self.gpa, std.mem.asBytes(&th));
            for (d.fields) |f| {
                const fh = [2]u32{ idxOf(TypeId, self.tlist.items, f.ty), @intCast(f.name.len) };
                try out.appendSlice(self.gpa, std.mem.asBytes(&fh));
                try out.appendSlice(self.gpa, f.name);
            }
        }
        for (self.slist.items) |sid| {
            const nm = self.m.rt.symbols.items[sid];
            const nl: u32 = @intCast(nm.len);
            try out.appendSlice(self.gpa, std.mem.asBytes(&nl));
            try out.appendSlice(self.gpa, nm);
        }
        for (self.recs.items) |r| {
            const is_fn = types.descs.items[r.obj_ty].kind == .fn_type;
            const rh = [3]u32{ idxOf(TypeId, self.tlist.items, r.obj_ty), if (is_fn) r.rel_idx else if (r.obj_ty == ty.ANY) idxOf(TypeId, self.tlist.items, r.length) else r.length, @intCast(r.payload.len) };
            try out.appendSlice(self.gpa, std.mem.asBytes(&rh));
            const off = out.items.len;
            try out.appendSlice(self.gpa, r.payload);
            if (is_fn) {
                if (root_fn) |rf| {
                    const fp = rf.slab_fns[rf.fn_idx - r.rel_idx];
                    for (fp.captures, 0..) |ct, ci| {
                        var v = std.mem.readInt(u64, out.items[off + ci * 8 ..][0..8], .little);
                        if (types.isRef(ct)) try self.encodeRef(&v, ct) else if (ct == ty.SYMBOL) try self.symEncCb(&v, ct);
                        std.mem.writeInt(u64, out.items[off + ci * 8 ..][0..8], v, .little);
                    }
                }
            } else {
                try types.forEachSlot(.ref, r.obj_ty, r.length, out.items.ptr + off, self, encodeRef);
                try types.forEachSlot(.sym, r.obj_ty, r.length, out.items.ptr + off, self, symEncCb);
            }
        }
    }
};

fn readTypesAndSyms(gpa: std.mem.Allocator, rt: anytype, bytes: []const u8, pos: *usize, ntypes: u32, nsyms: u32) !struct { tmap: []TypeId, smap: []u32 } {
    const types = &rt.types;
    const tmap = try gpa.alloc(TypeId, ntypes);
    errdefer gpa.free(tmap);
    for (0..ntypes) |i| {
        const th = try readVal([3]u32, bytes, pos);
        const tw: TypeWord = @bitCast(th[0]);
        if (tw.kind > @backingInt(ty.Kind.opt)) return error.MalformedGraph;
        const kind: ty.Kind = @fromBackingInt(@intCast(tw.kind));
        var fbuf: [32]ty.Field = undefined;
        if (th[2] > fbuf.len) return error.MalformedGraph;
        for (0..th[2]) |fi| {
            const fh = try readVal([2]u32, bytes, pos);
            if (fh[0] >= i or pos.* + fh[1] > bytes.len) return error.MalformedGraph;
            fbuf[fi] = .{ .name = bytes[pos.* .. pos.* + fh[1]], .ty = tmap[fh[0]] };
            pos.* += fh[1];
        }
        tmap[i] = switch (kind) {
            .unit => ty.UNIT,
            .bool => ty.BOOL,
            .symbol => ty.SYMBOL,
            .text => ty.TEXT,
            .never => ty.NEVER,
            .any => ty.ANY,
            .handle => ty.HANDLE,
            .int => types.internInt(tw.signed, tw.bits) catch return error.MalformedGraph,
            .float => if (tw.bits == 32) ty.F32 else if (tw.bits == 64) ty.F64 else return error.MalformedGraph,
            .node => if (th[2] == 0) (if (th[1] < i) try types.internNode(tmap[th[1]]) else return error.MalformedGraph) else try types.intern(.node, fbuf[0..th[2]], ty.UNIT),
            .fn_type => if (th[1] < i) try types.intern(.fn_type, fbuf[0..th[2]], tmap[th[1]]) else return error.MalformedGraph,
            .opt => if (th[1] < i) try types.internOpt(tmap[th[1]]) else return error.MalformedGraph,
        };
    }
    const smap = try gpa.alloc(u32, nsyms);
    errdefer gpa.free(smap);
    for (0..nsyms) |i| {
        const nl = try readVal(u32, bytes, pos);
        if (pos.* + nl > bytes.len) return error.MalformedGraph;
        smap[i] = try rt.internSymbol(bytes[pos.* .. pos.* + nl]);
        pos.* += nl;
    }
    return .{ .tmap = tmap, .smap = smap };
}

fn readRecs(gpa: std.mem.Allocator, dst_m: *mach.Machine, root_fn: ?*const emit.Fn, bytes: []const u8, pos: *usize, nrecs: u32, tmap: []const TypeId, smap: []const u32) ![]u64 {
    const types = &dst_m.rt.types;
    const ptrs = try gpa.alloc(u64, nrecs);
    errdefer gpa.free(ptrs);
    const fns = try gpa.alloc(?*emit.Fn, nrecs);
    defer gpa.free(fns);

    for (0..nrecs) |i| {
        const rh = try readVal([3]u32, bytes, pos);
        if (rh[0] >= tmap.len or pos.* + rh[2] > bytes.len) return error.MalformedGraph;
        const oty = tmap[rh[0]];
        if (types.descs.items[oty].kind == .fn_type) {
            if (root_fn) |rf| {
                if (rh[1] > rf.fn_idx) return error.MalformedGraph;
                const fp = rf.slab_fns[rf.fn_idx - rh[1]];
                if (fp.sig != oty or rh[2] != fp.captures.len * 8) return error.MalformedGraph;
                var caps: [emit.MAX_ARITY]u64 = undefined;
                for (0..fp.captures.len) |ci| {
                    caps[ci] = std.mem.readInt(u64, bytes[pos.* + ci * 8 ..][0..8], .little);
                    if (fp.captures[ci] == ty.SYMBOL) try symDecCb(smap, &caps[ci], ty.SYMBOL);
                }
                pos.* += rh[2];
                ptrs[i] = try dst_m.allocClosure(fp, caps[0..fp.captures.len]);
                fns[i] = fp;
            } else {
                if (rh[1] != 0) return error.MalformedGraph;
                ptrs[i] = try restoreFn(dst_m, oty, bytes[pos.* .. pos.* + rh[2]]);
                pos.* += rh[2];
                fns[i] = null;
            }
            continue;
        }
        const olen = if (oty == ty.ANY) (if (rh[1] < tmap.len) tmap[rh[1]] else return error.MalformedGraph) else rh[1];
        if (rh[2] != types.payloadLen(oty, olen)) return error.MalformedGraph;
        if (oty == ty.TEXT and !std.unicode.utf8ValidateSlice(bytes[pos.*..][0..rh[2]])) return error.MalformedGraph;
        const h = try dst_m.allocObj(oty, olen, rh[2]);
        const pay = heap.Arena.payload(h);
        @memcpy(pay[0..rh[2]], bytes[pos.*..][0..rh[2]]);
        pos.* += rh[2];
        ptrs[i] = @intFromPtr(h);
        fns[i] = null;
        try types.forEachSlot(.sym, oty, olen, pay, smap, symDecCb);
    }
    if (pos.* != bytes.len) return error.MalformedGraph;
    const Res = struct {
        types: *const ty.Table,
        ptrs: []const u64,
        fn cb(ctx: @This(), slot: *u64, exp: TypeId) !void {
            try resolveTypedRef(ctx.types, ctx.ptrs, slot, exp, false);
        }
    };
    const rctx: Res = .{ .types = types, .ptrs = ptrs };
    for (0..nrecs) |i| {
        if (fns[i]) |fp| {
            const csl = heap.Arena.slots(ptrs[i])[1 .. 1 + fp.captures.len];
            for (fp.captures, 0..) |ct, ci| if (types.isRef(ct)) try resolveTypedRef(types, ptrs, &csl[ci], ct, false);
        } else {
            const h = heap.Arena.hdr(ptrs[i]);
            if (types.descs.items[h.ty].kind != .fn_type) try types.forEachSlot(.ref, h.ty, h.length, heap.Arena.payload(h), rctx, Res.cb);
        }
    }
    return ptrs;
}

fn restoreFn(dst_m: *mach.Machine, oty: TypeId, src: []const u8) !u64 {
    if (!std.unicode.utf8ValidateSlice(src)) return error.MalformedGraph;
    const f = comp.compileWithGrants(dst_m.rt, src, null, &.{}, 0) catch return error.MalformedGraph;
    if (f.sig == oty) return dst_m.allocClosure(f, &.{});
    const tm = try mach.Machine.initEmpty(dst_m.rt, .{ .fuel = 10_000, .bytes = 64 * 1024 }, 0);
    defer tm.close();
    try tm.pushFrame(f, 0, &.{}, mach.NONE_SLOT);
    const res = tm.advance(10_000, null) catch return error.MalformedGraph;
    if (res != .done or res.done.ty != oty or (res.done.bits & 0x8000_0000_0000_0000) != 0 or heap.Arena.hdr(res.done.bits).length != 0) return error.MalformedGraph;
    return dst_m.allocClosure(@ptrFromInt(heap.Arena.slots(res.done.bits)[0]), &.{});
}

pub fn view(gpa: std.mem.Allocator, m: *const mach.Machine, root: mach.Value) ![]u8 {
    var enc: Encoder = .{ .gpa = gpa, .m = m };
    defer enc.deinit();
    const rty_idx = try enc.addType(root.ty);
    var rval = root.bits;
    if (root.ty == ty.SYMBOL) {
        try enc.symAddCb(&rval, ty.SYMBOL);
        rval = idxOf(u32, enc.slist.items, @intCast(root.bits));
    } else if (m.rt.types.isRef(root.ty) and root.bits != 0) {
        try enc.discCb(&rval, root.ty);
        try enc.discover(null);
        try enc.encodeRef(&rval, root.ty);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const hdr: Hdr = .{ .magic = MAGIC.*, .ver = VERSION, .ntypes = @intCast(enc.tlist.items.len), .nsyms = @intCast(enc.slist.items.len), .nrecs = @intCast(enc.recs.items.len), .rty_idx = rty_idx, .rval = rval };
    try out.appendSlice(gpa, std.mem.asBytes(&hdr));
    try enc.writeBody(null, &out);
    return out.toOwnedSlice(gpa);
}

pub fn restore(gpa: std.mem.Allocator, dst_m: *mach.Machine, bytes: []const u8) !mach.Value {
    var pos: usize = 0;
    const hdr = try readVal(Hdr, bytes, &pos);
    if (!std.mem.eql(u8, &hdr.magic, MAGIC) or hdr.ver != VERSION or hdr.rty_idx >= hdr.ntypes) return error.MalformedGraph;
    if (@as(u64, hdr.ntypes) * 12 > bytes.len or @as(u64, hdr.nsyms) * 4 > bytes.len or @as(u64, hdr.nrecs) * 12 > bytes.len) return error.MalformedGraph;
    const ts = try readTypesAndSyms(gpa, dst_m.rt, bytes, &pos, hdr.ntypes, hdr.nsyms);
    defer gpa.free(ts.tmap);
    defer gpa.free(ts.smap);
    const root_ty = ts.tmap[hdr.rty_idx];
    const ptrs = try readRecs(gpa, dst_m, null, bytes, &pos, hdr.nrecs, ts.tmap, ts.smap);
    defer gpa.free(ptrs);
    var rv = hdr.rval;
    try decodeVal(&dst_m.rt.types, ptrs, ts.smap, &rv, root_ty, false);
    return .{ .ty = root_ty, .bits = rv };
}

pub fn viewMachine(gpa: std.mem.Allocator, ch: *const mach.Machine) ![]u8 {
    if (ch.state != .ready or ch.frames.items.len == 0) return error.MalformedGraph;
    const root_fn = ch.frames.items[0].func;
    if (root_fn.src.len == 0 or root_fn.slab_fns.len == 0) return error.MalformedGraph;

    var enc: Encoder = .{ .gpa = gpa, .m = ch };
    defer enc.deinit();
    const fbuf = try gpa.alloc(FrameRec, ch.frames.items.len);
    defer gpa.free(fbuf);
    for (ch.frames.items, 0..) |fr, fi| {
        if (fr.func.slab_fns.ptr != root_fn.slab_fns.ptr or fr.func.fn_idx > root_fn.fn_idx) return error.MalformedGraph;
        const yi = fr.func.yieldIdx(fr.resume_off) orelse return error.MalformedGraph;
        if (fr.closure != 0) {
            var c = fr.closure;
            try enc.discCb(&c, fr.func.sig);
        }
        for (fr.func.slots, 0..) |st, si| {
            var v = ch.slots.items[fr.slots_off + si];
            try enc.visitVal(false, &v, st);
        }
        fbuf[fi] = .{ .rel_idx = root_fn.fn_idx - fr.func.fn_idx, .yield_idx = yi, .slots_off = fr.slots_off, .ret_slot = fr.ret_slot, .closure_ref = if (fr.closure == 0) mach.NONE_SLOT else enc.seen.get(fr.closure).? };
    }
    try enc.discover(root_fn);

    const svals = try gpa.alloc(u64, ch.slots.items.len);
    defer gpa.free(svals);
    @memcpy(svals, ch.slots.items);
    for (ch.frames.items) |fr| for (fr.func.slots, 0..) |st, si| {
        const idx = fr.slots_off + si;
        try enc.visitVal(true, &svals[idx], st);
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const hdr: MachHdr = .{
        .magic = MACH_MAGIC.*,
        .ver = MACH_VER,
        .fuel_left = ch.allowance.fuel,
        .bytes_limit = ch.allowance.bytes,
        .root_src_len = @intCast(root_fn.src.len),
        .nframes = @intCast(fbuf.len),
        .nslots = @intCast(svals.len),
        .ntypes = @intCast(enc.tlist.items.len),
        .nsyms = @intCast(enc.slist.items.len),
        .nrecs = @intCast(enc.recs.items.len),
    };
    try out.appendSlice(gpa, std.mem.asBytes(&hdr));
    try out.appendSlice(gpa, root_fn.src);
    try out.appendSlice(gpa, std.mem.sliceAsBytes(fbuf));
    try out.appendSlice(gpa, std.mem.sliceAsBytes(svals));
    try enc.writeBody(root_fn, &out);
    return out.toOwnedSlice(gpa);
}

pub fn restoreMachine(gpa: std.mem.Allocator, parent: *mach.Machine, bytes: []const u8) !u64 {
    const types = &parent.rt.types;
    var pos: usize = 0;
    const hdr = try readVal(MachHdr, bytes, &pos);
    if (!std.mem.eql(u8, &hdr.magic, MACH_MAGIC) or hdr.ver != MACH_VER or hdr.nframes == 0 or hdr.nframes > mach.MAX_FRAME_DEPTH) return error.MalformedGraph;
    if (parent.children.items.len >= mach.MAX_CHILDREN or hdr.fuel_left > parent.allowance.fuel or hdr.bytes_limit > parent.allowance.bytes) return error.InsufficientAllowance;
    if (@as(u64, hdr.nslots) * 8 > hdr.bytes_limit) return error.MalformedGraph;
    if (@as(u64, hdr.root_src_len) + @as(u64, hdr.nframes) * @sizeOf(FrameRec) + @as(u64, hdr.nslots) * 8 + @as(u64, hdr.ntypes) * 12 + @as(u64, hdr.nsyms) * 4 + @as(u64, hdr.nrecs) * 12 > bytes.len) return error.MalformedGraph;

    const root_src = bytes[pos .. pos + hdr.root_src_len];
    pos += hdr.root_src_len;
    if (!std.unicode.utf8ValidateSlice(root_src)) return error.MalformedGraph;
    const root_fn = comp.compileWithGrants(parent.rt, root_src, null, &.{}, 0) catch return error.MalformedGraph;

    const fbuf = try gpa.alloc(FrameRec, hdr.nframes);
    defer gpa.free(fbuf);
    for (0..hdr.nframes) |fi| fbuf[fi] = try readVal(FrameRec, bytes, &pos);
    const svals = try gpa.alloc(u64, hdr.nslots);
    defer gpa.free(svals);
    for (0..hdr.nslots) |si| svals[si] = try readVal(u64, bytes, &pos);

    const ts = try readTypesAndSyms(gpa, parent.rt, bytes, &pos, hdr.ntypes, hdr.nsyms);
    defer gpa.free(ts.tmap);
    defer gpa.free(ts.smap);

    const ch = try mach.Machine.initEmpty(parent.rt, .{ .fuel = hdr.fuel_left, .bytes = hdr.bytes_limit }, 0);
    errdefer ch.close();
    const ptrs = try readRecs(gpa, ch, root_fn, bytes, &pos, hdr.nrecs, ts.tmap, ts.smap);
    defer gpa.free(ptrs);

    try ch.slots.appendSlice(parent.rt.gpa, svals);
    var expected_off: u32 = 0;
    for (fbuf, 0..) |fr, fi| {
        if (fr.rel_idx > root_fn.fn_idx) return error.MalformedGraph;
        const fp = root_fn.slab_fns[root_fn.fn_idx - fr.rel_idx];
        if (fr.yield_idx >= fp.yield_offs.len or fr.slots_off != expected_off or fr.slots_off + fp.slots.len > hdr.nslots) return error.MalformedGraph;
        expected_off += @intCast(fp.slots.len);
        if (fi == 0) {
            if (fr.ret_slot != mach.NONE_SLOT) return error.MalformedGraph;
        } else if (fr.ret_slot != mach.NONE_SLOT) {
            const prev = ch.frames.items[fi - 1];
            if (fr.ret_slot < prev.slots_off or fr.ret_slot >= prev.slots_off + prev.func.slots.len) return error.MalformedGraph;
            if (prev.func.slots[fr.ret_slot - prev.slots_off] != types.descs.items[fp.sig].inner) return error.MalformedGraph;
        }
        var clos: u64 = 0;
        if (fr.closure_ref != mach.NONE_SLOT) {
            clos = @as(u64, fr.closure_ref) + 1;
            try resolveTypedRef(types, ptrs, &clos, fp.sig, false);
            if (heap.Arena.hdr(clos).length != fp.captures.len) return error.MalformedGraph;
        } else if (fp.captures.len > 0) return error.MalformedGraph;
        for (fp.slots, 0..) |st, si| {
            const idx = fr.slots_off + si;
            try decodeVal(types, ptrs, ts.smap, &ch.slots.items[idx], st, true);
        }
        try ch.frames.append(parent.rt.gpa, .{ .func = fp, .closure = clos, .resume_off = fp.yield_offs[fr.yield_idx], .slots_off = fr.slots_off, .ret_slot = fr.ret_slot });
    }
    if (expected_off != hdr.nslots) return error.MalformedGraph;
    return parent.attachChild(ch);
}
