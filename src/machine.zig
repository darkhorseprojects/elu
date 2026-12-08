const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");
const emit = @import("emit.zig");
const heap = @import("heap.zig");

const TypeId = ty.TypeId;
const Fn = emit.Fn;
pub const MAX_FRAME_DEPTH: usize = 1024;
pub const MAX_CHILDREN: usize = 256;
pub const NONE_SLOT: u32 = std.math.maxInt(u32);

pub const Value = struct { ty: TypeId, bits: u64 = 0 };
pub const Allowance = struct { fuel: u64 = 1_000_000_000, bytes: u64 = 64 * 1024 * 1024 };
pub const RequestInfo = struct { ticket: u64, host_id: u32, args: []const Value };
pub const FailInfo = struct { reason: []const u8 };
pub const Reply = struct { ticket: u64, value: Value };
pub const Frame = struct { func: *Fn, closure: u64 = 0, resume_off: u32 = 0, slots_off: u32 = 0, ret_slot: u32 = NONE_SLOT };
pub const HostFn = *const fn (ctx: *anyopaque, m: *Machine, args: []const Value) anyerror!Value;
pub const HostEntry = struct { name: []const u8, sig: TypeId, func: HostFn, ctx: *anyopaque, is_async: bool = false };
pub const State = union(enum) { ready, pending: RequestInfo, done: Value, failed: FailInfo };
const Pending = struct { args: std.ArrayList(Value) = .empty, ret_slot: u32 = NONE_SLOT, next_ticket: u64 = 1 };

pub const Machine = struct {
    rt: *elu.Runtime,
    arena: heap.Arena,
    frames: std.ArrayList(Frame) = .empty,
    slots: std.ArrayList(u64) = .empty,
    children: std.ArrayList(?*Machine) = .empty,
    pending: Pending = .{},
    allowance: Allowance,
    fuel_used: u64 = 0,
    state: State = .ready,
    grants: u64 = std.math.maxInt(u64),

    pub fn initEmpty(rt: *elu.Runtime, allowance: Allowance, grants: u64) !*Machine {
        const m = try rt.gpa.create(Machine);
        errdefer rt.gpa.destroy(m);
        var ar = try heap.Arena.reserve(@intCast(@min(allowance.bytes, 256 * 1024 * 1024)));
        errdefer ar.deinit();
        m.* = .{ .rt = rt, .arena = ar, .allowance = allowance, .grants = grants };
        return m;
    }

    pub fn create(rt: *elu.Runtime, entry: *Fn, args: []const Value, allowance: Allowance) !*Machine {
        const m = try initEmpty(rt, allowance, std.math.maxInt(u64));
        errdefer m.close();
        try m.pushFrame(entry, 0, args, NONE_SLOT);
        return m;
    }

    pub fn close(self: *Machine) void {
        const gpa = self.rt.gpa;
        for (self.children.items) |*slot| if (slot.*) |ch| {
            self.allowance.fuel += ch.allowance.fuel;
            self.allowance.bytes += ch.allowance.bytes;
            ch.close();
            slot.* = null;
        };
        self.children.deinit(gpa);
        self.frames.deinit(gpa);
        self.slots.deinit(gpa);
        self.pending.args.deinit(gpa);
        self.arena.deinit();
        gpa.destroy(self);
    }

    pub fn topFrame(self: *Machine) *Frame {
        return &self.frames.items[self.frames.items.len - 1];
    }

    pub fn pushFrame(self: *Machine, f: *Fn, closure: u64, args: []const Value, ret_slot: u32) !void {
        if (self.frames.items.len >= MAX_FRAME_DEPTH) return error.StackOverflow;
        if ((self.slots.items.len + f.slots.len) * 8 > self.allowance.bytes) return error.MemoryExhausted;
        const off: u32 = @intCast(self.slots.items.len);
        try self.slots.resize(self.rt.gpa, off + f.slots.len);
        @memset(self.slots.items[off..], 0);
        for (args, 0..) |a, i| self.slots.items[off + i] = a.bits;
        try self.frames.append(self.rt.gpa, .{ .func = f, .closure = closure, .slots_off = off, .ret_slot = ret_slot });
    }

    fn finishFrame(self: *Machine, val: Value) bool {
        const popped = self.frames.pop().?;
        self.slots.items.len = popped.slots_off;
        if (popped.ret_slot != NONE_SLOT and self.frames.items.len > 0) {
            self.slots.items[popped.ret_slot] = val.bits;
            self.state = .ready;
            return false;
        }
        self.state = .{ .done = val };
        return true;
    }

    pub fn allocObj(self: *Machine, obj_ty: TypeId, length: u32, payload_bytes: usize) !*heap.ObjHeader {
        const ext = std.mem.alignForward(usize, heap.UNIT + payload_bytes, heap.UNIT);
        if (self.arena.cursor + ext > self.arena.next_gc or self.arena.cursor + ext > self.arena.limit) {
            try self.collect();
            if (self.arena.cursor + ext > self.arena.limit) try self.arena.ensureLimit(ext, self.allowance.bytes);
        }
        return self.arena.allocate(obj_ty, length, payload_bytes) catch {
            try self.arena.ensureLimit(ext, self.allowance.bytes);
            return self.arena.allocate(obj_ty, length, payload_bytes);
        };
    }

    pub fn allocBytes(self: *Machine, str_ty: TypeId, bytes: []const u8) !u64 {
        const h = try self.allocObj(str_ty, @intCast(bytes.len), bytes.len);
        @memcpy(heap.Arena.payload(h)[0..bytes.len], bytes);
        return @intFromPtr(h);
    }

    pub fn allocAny(self: *Machine, inner_ty: TypeId, val: u64) !u64 {
        const p = @intFromPtr(try self.allocObj(ty.ANY, inner_ty, 8));
        heap.Arena.slots(p)[0] = val;
        return p;
    }

    pub fn allocClosure(self: *Machine, f: *Fn, caps: []const u64) !u64 {
        const p = @intFromPtr(try self.allocObj(f.sig, @intCast(caps.len), (1 + caps.len) * 8));
        const sl = heap.Arena.slots(p);
        sl[0] = @intFromPtr(f);
        for (caps, 0..) |v, i| sl[1 + i] = v;
        return p;
    }

    pub fn collect(self: *Machine) !void {
        const gpa = self.rt.gpa;
        var rlist: std.ArrayList(heap.Root) = .empty;
        defer rlist.deinit(gpa);
        for (self.frames.items) |*fr| {
            if (fr.closure != 0) try rlist.append(gpa, .{ .slot = &fr.closure, .ty = fr.func.sig });
            for (fr.func.slots, 0..) |st, si| if (self.rt.types.isRef(st)) try rlist.append(gpa, .{ .slot = &self.slots.items[fr.slots_off + si], .ty = st });
        }
        if (self.state == .done and self.rt.types.isRef(self.state.done.ty)) try rlist.append(gpa, .{ .slot = &self.state.done.bits, .ty = self.state.done.ty });
        try self.arena.collect(gpa, &self.rt.types, rlist.items, self.allowance.bytes);
    }

    pub fn fail(self: *Machine, reason: []const u8) State {
        self.state = .{ .failed = .{ .reason = reason } };
        return self.state;
    }

    pub fn invoke(self: *Machine, ctx: *emit.ExecCtx, callee: u64, args: []const Value, ret_slot: u32) !u32 {
        if ((callee & 0x8000_0000_0000_0000) != 0) {
            const hid: u32 = @intCast(callee & 0x7fff_ffff);
            if (hid >= self.rt.hosts.items.len or hid >= 64 or (self.grants & (@as(u64, 1) << @intCast(hid))) == 0) return error.AuthorityDenied;
            const h = self.rt.hosts.items[hid];
            if (h.is_async) {
                const tk = self.pending.next_ticket;
                self.pending.next_ticket += 1;
                self.pending.args.items.len = 0;
                try self.pending.args.appendSlice(self.rt.gpa, args);
                self.pending.ret_slot = ret_slot;
                self.state = .{ .pending = .{ .ticket = tk, .host_id = hid, .args = self.pending.args.items } };
                return 2;
            }
            const res = try h.func(h.ctx, self, args);
            if (ret_slot != NONE_SLOT) {
                self.slots.items[ret_slot] = res.bits;
                return 0;
            }
            ctx.result = res.bits;
            return 4;
        }
        if (callee == 0 or !self.arena.contains(callee)) return error.InvalidReference;
        try self.pushFrame(@ptrFromInt(heap.Arena.slots(callee)[0]), callee, args, ret_slot);
        return 3;
    }

    pub fn advance(self: *Machine, quantum: u64, reply: ?Reply) !State {
        switch (self.state) {
            .done, .failed => return self.state,
            .pending => |req| {
                const rep = reply orelse return self.state;
                if (rep.ticket != req.ticket) return error.InvalidTicket;
                if (self.pending.ret_slot != NONE_SLOT) {
                    self.slots.items[self.pending.ret_slot] = rep.value.bits;
                    self.state = .ready;
                } else {
                    self.state = .{ .done = rep.value };
                    return self.state;
                }
            },
            .ready => {},
        }
        var q = quantum;
        if (q == 0) return .ready;

        while (self.frames.items.len > 0) {
            const fr = self.topFrame();
            const ret_ty = self.rt.types.descs.items[fr.func.sig].inner;
            const ic: i64 = @intCast(@min(self.allowance.fuel, q));
            var ctx: emit.ExecCtx = .{
                .credit = ic,
                .resume_ptr = if (fr.resume_off == 0) 0 else @intFromPtr(fr.func.code.ptr) + fr.resume_off,
                .machine = @ptrCast(self),
            };
            const st = fr.func.call(&ctx, self.slots.items[fr.slots_off..].ptr);
            const spent: u64 = @intCast(ic - ctx.credit);
            self.allowance.fuel -= spent;
            self.fuel_used += spent;
            q -= spent;
            switch (st) {
                0 => if (self.finishFrame(.{ .ty = ret_ty, .bits = ctx.result })) return self.state,
                4 => {
                    self.state = .{ .done = .{ .ty = ret_ty, .bits = ctx.result } };
                    return self.state;
                },
                1 => {
                    self.topFrame().resume_off = @intCast(ctx.resume_off);
                    return if (self.allowance.fuel < q) self.fail("fuel exhausted") else .ready;
                },
                2 => {
                    if (self.frames.items.len > 0) self.topFrame().resume_off = @intCast(ctx.resume_off);
                    return self.state;
                },
                3 => if (ctx.resume_off != 0 and self.frames.items.len >= 2) {
                    self.frames.items[self.frames.items.len - 2].resume_off = @intCast(ctx.resume_off);
                },
                else => return self.fail("invalid native status"),
            }
        }
        return self.state;
    }

    pub fn attachChild(self: *Machine, ch: *Machine) !u64 {
        if (self.children.items.len >= MAX_CHILDREN or ch.allowance.fuel > self.allowance.fuel or ch.allowance.bytes > self.allowance.bytes) return error.InsufficientAllowance;
        self.allowance.fuel -= ch.allowance.fuel;
        self.allowance.bytes -= ch.allowance.bytes;
        try self.children.append(self.rt.gpa, ch);
        return self.children.items.len;
    }

    pub fn spawnChild(self: *Machine, entry: *Fn, args: []const Value, sub: Allowance, grants: u64) !u64 {
        const ch = try initEmpty(self.rt, sub, grants & self.grants);
        errdefer ch.close();
        try ch.pushFrame(entry, 0, args, NONE_SLOT);
        return self.attachChild(ch);
    }

    pub fn getChild(self: *Machine, cid: u64) ?*Machine {
        return if (cid > 0 and cid <= self.children.items.len) self.children.items[cid - 1] else null;
    }
};
