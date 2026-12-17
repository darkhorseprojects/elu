const std = @import("std");
const R = @import("../reduce.zig");
const P = @import("../plan.zig");
pub const Target = switch (@import("builtin").cpu.arch) {
    .x86_64 => @import("x64.zig"),
    .aarch64 => @import("arm64.zig"),
    .riscv64 => @import("rv64.zig"),
    else => @compileError("unsupported architecture"),
};
const E = @This();
const Fix = struct { at: u32, id: u16 };
const Move = struct { dst: u16, src: u16 };
const gp: u16 = 0x8000;
const fp: u16 = 0x8100;
const result = gp + Target.result;
const second = gp + Target.rhs;
const third = gp + Target.arg[1];
const saved = Target.gp ++ [_]u8{Target.quota};
const outbound = 14 + saved.len + Target.fp.len;
const base = outbound + 6;
const Frame = struct {
    ends: [2][16]u16 = @splat(@splat(0)),
    scratch: [Target.scratch.len]u16 = @splat(0),
    next_event: u16 = 0,
    spills: std.ArrayList(u16) = .empty,
    moves: std.ArrayList(Move) = .empty,
    fn allocate(f: *Frame, gpa: std.mem.Allocator, float: bool, i: u16, end: u16) !u16 {
        if (!float and end < f.next_event) {
            for (&f.scratch, Target.scratch) |*until, reg| if (until.* < i) {
                until.* = end;
                return gp + reg;
            };
        }
        const bank: []const u8 = if (float) &Target.fp else &Target.gp;
        for (bank, 0..) |id, k| {
            const until = &f.ends[@intFromBool(float)][k];
            if (until.* < i) {
                until.* = end;
                return (if (float) @as(u16, fp) else gp) + id;
            }
        }
        for (f.spills.items, base..) |*until, k| if (until.* < i) {
            until.* = end;
            return @intCast(k);
        };
        if ((base + f.spills.items.len) * 8 >= 12288) return error.SpillStackOverflow;
        try f.spills.append(gpa, end);
        return @intCast(base + f.spills.items.len - 1);
    }
};
x: Target = .{},
gpa: std.mem.Allocator,
fixes: std.ArrayList(Fix) = .empty,
service: usize,
data_offset: u8,
balance_offset: u32,
stubs: [256]u32 = @splat(0),

pub fn compile(e: *E, r: *R, check: bool) !void {
    const count = r.m.funcs.items.len;
    if (!check) {
        r.emitter = e;
        try e.x.buf.ensureUnusedCapacity(e.gpa, 512);
        e.x.stub(e.service);
        for ([_]u8{ @backingInt(R.Op.loop), @backingInt(R.Op.put), @backingInt(R.Op.trap), 254, 255 }) |tag| {
            e.stubs[tag] = e.x.pos();
            e.x.imm(Target.tag, tag);
            e.x.patch(e.x.rel(.jump, null), 0);
        }
    }
    for (0..count) |id| try function(r, @intCast(id));
    for (e.fixes.items) |fix| e.x.patch(fix.at, r.m.funcs.items[fix.id].offset);
}
fn move(e: *E, d: u16, s: u16) void {
    if (d == s) return;
    const x = &e.x;
    if (s < gp and d < gp) {
        x.mem(Target.result, s, .load, false);
        x.mem(Target.result, d, .store, false);
    } else if (s < gp) x.mem(@truncate(d), s, .load, d >= fp) else if (d < gp) x.mem(@truncate(s), d, .store, s >= fp) else if ((s >= fp) == (d >= fp)) x.move(@truncate(d), @truncate(s), d >= fp) else {
        x.mem(@truncate(s), 3, .store, s >= fp);
        x.mem(@truncate(d), 3, .load, d >= fp);
    }
}
fn parallel(e: *E, moves: *std.ArrayList(Move)) !void {
    try e.x.buf.ensureUnusedCapacity(e.gpa, 128 * moves.items.len + 512);
    while (moves.items.len != 0) {
        for (moves.items, 0..) |m, k| {
            for (moves.items) |other| {
                if (other.src == m.dst) break;
            } else {
                e.move(m.dst, m.src);
                _ = moves.swapRemove(k);
                break;
            }
        } else {
            // Redirect all readers of the cycle head to one scratch word.
            const src = moves.items[0].src;
            e.move(4, src);
            for (moves.items) |*m| if (m.src == src) {
                m.src = 4;
            };
        }
    }
}
fn runtime(e: *E, tag: u64) void {
    const x = &e.x;
    x.mem(Target.ctx, 0, .load, false);
    const stub = if (tag < 256) e.stubs[tag] else 0;
    if (stub == 0) x.imm(Target.tag, tag);
    x.balance(e.balance_offset, true);
    if (Target.fixed) for (Target.fp, 6..) |reg, k| x.mem(reg, @intCast(k), .store, true);
    x.patch(x.rel(.call, null), stub);
    if (Target.fixed) for (Target.fp, 6..) |reg, k| x.mem(reg, @intCast(k), .load, true);
    x.balance(e.balance_offset, false);
}
fn rc(e: *E, p: *P, i: u16, edge: P.Edge) !void {
    const ids = p.actions.get(P.key(i, edge)) orelse return;
    try e.x.buf.ensureUnusedCapacity(e.gpa, 256 * ids.items.len + 512);
    for (ids.items) |id| {
        e.move(gp + Target.arg[0], p.t[id].reg);
        e.runtime(if (edge == .retain) 254 else 255);
    }
}
fn phis(e: *E, f: *Frame, t: []R.Slot, parent: u16, i: u16, edge: usize, allocate: bool) !void {
    for (t[parent + 1 ..]) |*v| {
        if (v.op != .phi or v.aux != parent) break;
        const u = t[v.args[edge]];
        if (allocate) v.reg = try f.allocate(e.gpa, v.flags.class == .fp, i, v.last_use);
        if (u.reg != v.reg) try f.moves.append(e.gpa, .{ .dst = v.reg, .src = u.reg });
    }
    try e.parallel(&f.moves);
}
fn preserve(e: *E, save: bool) void {
    for (saved, 14..) |reg, k| e.x.mem(reg, @intCast(k), if (save) .store else .load, false);
    for (Target.fp, 14 + saved.len..) |reg, k| e.x.mem(reg, @intCast(k), if (save) .store else .load, true);
}
pub fn function(r: *R, id: u16) anyerror!void {
    const t = try r.reduce(id);
    defer r.tape.clearRetainingCapacity();
    try r.verify();
    const e = r.emitter orelse return;
    var plan: P = .{ .gpa = e.gpa, .t = t };
    defer plan.deinit();
    try P.plan(&plan, Target);
    var cold: std.ArrayList(struct { at: u32, resume_at: u32 }) = .empty;
    defer cold.deinit(e.gpa);
    const x = &e.x;
    const start = x.pos();
    var frame: Frame = .{};
    defer frame.moves.deinit(e.gpa);
    defer frame.spills.deinit(e.gpa);
    var exits: std.ArrayList(u32) = .empty;
    defer exits.deinit(e.gpa);
    var flow: [256]struct { header: u32 = 0, cond: u32 = 0, end: u32 = 0, br: u16 = 0 } = undefined;
    var depth: usize = 0;
    for (t, 0..) |*v, k| {
        if (v.flags.skip) continue;
        const i: u16 = @intCast(k);
        try x.buf.ensureUnusedCapacity(e.gpa, 1024);
        const op = v.op;
        const args = v.operands();
        const a = t[args[0]];
        const b = t[args[1]];
        const c = t[args[2]];
        const float = a.flags.class == .fp;
        const aux = v.aux;
        if (op == .phi) {
            try e.rc(&plan, i, .discard);
            continue;
        }
        while (plan.events.items.len != 0 and plan.events.items[plan.events.items.len - 1].at < i) _ = plan.events.pop();
        frame.next_event = if (plan.events.getLastOrNull()) |event| event.at else 65535;
        if (v.flags.class != .none) {
            const latch = a.op == .phi and t[a.aux].op == .loop and t[a.aux].aux == i + 1 and a.args[1] == i;
            if (latch and a.flags.class == v.flags.class and v.flags.class != .obj and a.args[3] == 0) v.reg = a.reg else v.reg = try frame.allocate(e.gpa, v.flags.class == .fp, i, v.last_use);
        }
        try e.rc(&plan, i, .retain);
        var src: u16 = result;
        switch (op) {
            .entry => {
                x.imm(Target.arg[0], v.args[0]);
                x.mem(Target.arg[1], 0, .addr, false);
                e.runtime(@backingInt(op));
            },
            .param => x.param(aux),
            .constant => x.imm(Target.result, v.bits()),
            .loop => {
                try e.phis(&frame, t, i, i, 0, true);
                for (t[i + 1 ..], i + 1..) |*phi, j| {
                    if (phi.op != .phi or phi.aux != i) break;
                    if (phi.flags.class != .obj) continue;
                    phi.flags.unique = phi.flags.unique and t[phi.args[0]].flags.unique;
                    const tail = t[phi.args[1]];
                    phi.flags.hoist = phi.flags.hoist and (phi.args[1] == j or (tail.flags.raw and phi.flags.unique));
                    if (!phi.flags.hoist) continue;
                    try x.buf.ensureUnusedCapacity(e.gpa, 512);
                    e.move(result, phi.reg);
                    x.data(e.data_offset);
                    phi.args[4] = try frame.allocate(e.gpa, false, i, aux);
                    e.move(phi.args[4], result);
                }
                flow[depth] = .{ .header = x.pos() };
                depth += 1;
                // The hot edge subtracts once. Only the cold edge reconciles fuel debt.
                const at = x.budget(v.args[0]);
                try cold.append(e.gpa, .{ .at = at, .resume_at = x.pos() });
            },
            .branch => {
                if (t[aux].op != .back) {
                    flow[depth] = .{};
                    depth += 1;
                }
                const edge = &flow[depth - 1];
                edge.br = i;
                if (!a.flags.fused) e.move(result, a.reg);
                edge.cond = x.rel(.branch, if (a.flags.fused) a.op else null);
                try e.rc(&plan, i, .yes);
            },
            .jump => {
                try e.phis(&frame, t, aux, i, 0, true);
                const edge = &flow[depth - 1];
                edge.end = x.rel(.jump, null);
                x.patch(edge.cond, x.pos());
                try e.rc(&plan, edge.br, .no);
            },
            .merge, .back => {
                depth -= 1;
                const edge = flow[depth];
                try e.phis(&frame, t, if (op == .back) aux else i, i, 1, false);
                if (op == .back) {
                    x.patch(x.rel(.jump, null), edge.header);
                    x.patch(edge.cond, x.pos());
                    try e.rc(&plan, edge.br, .no);
                } else x.patch(edge.end, x.pos());
            },
            .ret => {
                if (args[0] != 0) e.move(result, a.reg) else x.imm(Target.result, 0);
                try exits.append(e.gpa, x.rel(.jump, null));
            },
            .select => {
                e.move(result, a.reg);
                e.move(second, b.reg);
                e.move(third, c.reg);
                x.select();
            },
            .call, .invoke, .node => {
                var mask: u64 = 0;
                for (args, 0..) |u, j| {
                    if (u == 0) break;
                    if (t[u].flags.class == .obj) mask |= @as(u64, 1) << @intCast(j);
                    try frame.moves.append(e.gpa, .{ .dst = @intCast(outbound + j), .src = t[u].reg });
                }
                const count = frame.moves.items.len;
                try e.parallel(&frame.moves);
                x.mem(Target.arg[0], outbound, .addr, false);
                if (op == .node) {
                    x.imm(Target.arg[1], count);
                    x.imm(Target.arg[2], mask);
                    e.runtime(@backingInt(op));
                } else {
                    x.mem(Target.ctx, 0, .load, false);
                    x.balance(e.balance_offset, true);
                    if (op == .invoke) {
                        e.move(third, t[aux].reg);
                        x.invoke(e.data_offset);
                    } else try e.fixes.append(e.gpa, .{ .at = x.rel(.call, null), .id = aux });
                    x.balance(e.balance_offset, false);
                }
            },
            .f64 => {
                e.move(result, a.reg);
                x.convert();
                src = fp + Target.result;
            },
            .removed => src = 5,
            else => {
                const division = (op == .div or op == .rem) and !float;
                if (@backingInt(op) >= @backingInt(R.Op.add) and (!division or v.flags.raw)) {
                    const bank: u16 = if (float) fp else gp;
                    e.move(bank + Target.result, a.reg);
                    const imm = v.flags.fused and @backingInt(op) < @backingInt(R.Op.lt);
                    if (!imm) e.move(bank + Target.rhs, b.reg);
                    x.binary(op, float, v.flags.fused, if (imm) b.bits() else null);
                    if (v.flags.class == .fp) src = fp + Target.result;
                    if (v.flags.fused and !imm) continue;
                } else if (op == .i64 and !float) src = a.reg else if (v.flags.raw and (op == .get or a.flags.unique)) {
                    e.move(result, if (a.flags.hoist) a.args[4] else a.reg);
                    if (!a.flags.hoist) x.data(e.data_offset);
                    e.move(second, b.reg);
                    if (op == .put) e.move(third, c.reg);
                    x.access(aux == 1, op == .put);
                    if (op == .put) src = a.reg;
                } else {
                    for (Target.arg, 0..) |d, j| {
                        if (args[j] != 0) e.move(gp + d, t[args[j]].reg) else x.imm(d, 0);
                    }
                    if (op == .capture) x.mem(Target.arg[0], 2, .load, false);
                    if (op == .pop) x.mem(Target.arg[1], 5, .addr, false);
                    if (op == .init_field) x.imm(Target.arg[2], @intFromBool(b.flags.class == .obj));
                    e.runtime(@as(u64, @backingInt(op)) | (if (op == .put or op == .get) @as(u64, 0) else @as(u64, aux) << 16) | (@as(u64, @intFromBool(op == .literal and v.flags.raw)) << 8));
                }
            },
        }
        if (v.flags.class != .none) e.move(v.reg, src);
        try e.rc(&plan, i, .release);
        try e.rc(&plan, i, .discard);
        if (x.pos() > 0x4000000) return error.CodeTooLarge;
    }
    try x.buf.ensureUnusedCapacity(e.gpa, 2048);
    const size: u32 = @intCast(((base + frame.spills.items.len) * 8 + 15) & ~@as(usize, 15));
    for (exits.items) |at| x.patch(at, x.pos());
    x.balance(e.balance_offset, true);
    e.preserve(false);
    x.leave(size);
    for (cold.items) |edge| {
        try x.buf.ensureUnusedCapacity(e.gpa, 1024);
        x.patch(edge.at, x.pos());
        e.runtime(@backingInt(R.Op.loop));
        x.patch(x.rel(.jump, null), edge.resume_at);
    }
    r.m.funcs.items[id].offset = x.pos();
    x.enter(size);
    e.preserve(true);
    x.mem(Target.ctx, 0, .store, false);
    x.mem(Target.arg[0], 1, .store, false);
    x.mem(Target.arg[1], 2, .store, false);
    x.balance(e.balance_offset, false);
    x.patch(x.rel(.jump, null), start);
}
