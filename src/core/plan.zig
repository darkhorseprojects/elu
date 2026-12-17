const std = @import("std");
const R = @import("reduce.zig");
const Plan = @This();
const Set = std.AutoHashMapUnmanaged(u16, void);
const Branch = struct { exit: Set, other: Set = .empty, tail: u32, arm: u32 = 0 };
pub const Edge = enum(u3) { retain, release, yes, no, discard };
const Event = struct { at: u16, fixed: bool };
gpa: std.mem.Allocator,
t: []R.Slot,
live: Set = .empty,
actions: std.AutoHashMapUnmanaged(u32, std.ArrayList(u16)) = .empty,
events: std.ArrayList(Event) = .empty,
latches: [256]u16 = undefined,
depth: usize = 0,

pub fn deinit(p: *Plan) void {
    var it = p.actions.valueIterator();
    while (it.next()) |list| list.deinit(p.gpa);
    p.actions.deinit(p.gpa);
    p.events.deinit(p.gpa);
    p.live.deinit(p.gpa);
}
pub fn key(at: u16, edge: Edge) u32 {
    return @as(u32, at) * 8 + @backingInt(edge);
}
fn action(p: *Plan, i: u16, edge: Edge, u: u16) !void {
    const e = try p.actions.getOrPut(p.gpa, key(i, edge));
    if (!e.found_existing) e.value_ptr.* = .empty;
    try e.value_ptr.append(p.gpa, u);
}
fn use(p: *Plan, u: u16, i: u16, owns: bool) !void {
    if (u == 0) return;
    const def = &p.t[u];
    if (def.reg != 65535) {
        // Before first demand, last_use is the definition's loop depth.
        const level = def.last_use;
        def.last_use = if (level < p.depth) p.latches[level] else i;
        def.reg = 65535;
    }
    if (def.flags.class != .obj) return;
    const live = (try p.live.getOrPut(p.gpa, u)).found_existing;
    // Perceus: owning a live value costs +1, borrowing a dead one costs -1.
    if (owns and live) {
        def.flags.unique = false;
        try p.action(i, .retain, u);
    } else if (!owns and !live) try p.action(i, .release, u);
}
fn inputs(p: *Plan, parent: u16, i: u16, side: usize) !void {
    for (p.t[parent + 1 ..]) |v| {
        if (v.op != .phi or v.aux != parent) break;
        const u = v.args[side];
        if (side == 1 and p.t[parent].op == .loop and p.t[u].op == .phi) p.t[u].args[3] = 1;
        try p.use(u, i, true);
    }
}
fn combine(p: *Plan, i: u16, other: *Set) !void {
    var a = p.live.keyIterator();
    while (a.next()) |id| if (!other.contains(id.*)) try p.action(i, .no, id.*);
    var b = other.keyIterator();
    while (b.next()) |id| if (!(try p.live.getOrPut(p.gpa, id.*)).found_existing) try p.action(i, .yes, id.*);
    other.deinit(p.gpa);
}
pub fn plan(p: *Plan, comptime Target: type) !void {
    const t = p.t;
    var frames: [256]Branch = undefined;
    var n: usize = 0;
    var w: u32 = 0;
    var i: u16 = @intCast(t.len);
    while (i != 0) {
        i -= 1;
        const v = &t[i];
        const args = v.operands();
        const a = args[0];
        const b = args[1];
        const used = v.reg == 65535;
        if (!used) v.last_use = i;
        const fp = t[a].flags.class == .fp;
        const pure = switch (v.op) {
            .constant, .len, .select, .f64, .add, .sub, .mul, .band, .bor, .xor, .shl, .shr, .lt, .le, .gt, .ge, .eq, .ne => true,
            else => false,
        };
        if (pure and !used) {
            v.flags.skip = true;
            continue;
        }
        const discard = v.flags.class == .obj and !p.live.remove(i);
        if (discard) try p.action(i, .discard, i);
        if (v.op == .phi) {
            if (t[v.aux].op == .loop) v.last_use = @max(v.last_use, t[v.aux].aux);
            if (discard) try p.events.append(p.gpa, .{ .at = i, .fixed = false });
            continue;
        }
        switch (v.op) {
            .merge, .back => {
                frames[n] = .{ .exit = p.live, .tail = w };
                n += 1;
                w = 0;
                if (v.op == .back) {
                    p.latches[p.depth] = i;
                    p.depth += 1;
                    p.live = .empty;
                    var it = frames[n - 1].exit.keyIterator();
                    while (it.next()) |u| if (u.* < v.aux) {
                        try p.live.put(p.gpa, u.*, {});
                    };
                } else p.live = try p.live.clone(p.gpa);
                try p.inputs(if (v.op == .back) v.aux else i, i, 1);
            },
            .jump => {
                const frame = &frames[n - 1];
                frame.other = p.live;
                frame.arm = w;
                p.live = frame.exit;
                w = 0;
                try p.inputs(v.aux, i, 0);
            },
            .branch => {
                const frame = &frames[n - 1];
                if (t[v.aux].op == .back) try p.combine(i, &frame.exit) else {
                    try p.combine(i, &frame.other);
                    w = frame.tail + @max(frame.arm, w);
                    n -= 1;
                }
                if (a + 1 == i and t[t[a].args[0]].flags.class == .gp) switch (t[a].op) {
                    .lt, .le, .gt, .ge, .eq, .ne => if (t[a].reg != 65535) {
                        t[a].flags.fused = true;
                    },
                    else => {},
                };
            },
            .entry, .loop => {
                v.args[0] = @intCast(w + 1);
                if (v.op == .loop) {
                    n -= 1;
                    p.depth -= 1;
                    w = frames[n].tail;
                    try p.inputs(i, i, 0);
                }
            },
            .ret => {
                p.live.clearRetainingCapacity();
                w = 0;
            },
            else => {},
        }
        w += 1;
        if (v.op == .invoke) try p.use(v.aux, i, false);
        for (args, 0..) |u, k| {
            const owns = switch (v.op) {
                .call, .invoke, .node, .init_field, .ret, .pop => true,
                .put => k != 1,
                else => false,
            };
            try p.use(u, i, owns);
        }
        if (b != 0 and t[b].op == .constant and !fp and Target.fitsImm(v.op, t[b].bits())) v.flags.fused = true;
        const fixed = Target.fixed and (v.op == .shl or v.op == .shr or v.op == .div or v.op == .rem);
        const calls = switch (v.op) {
            .constant, .param, .ret, .merge, .jump, .branch, .back, .select, .add, .sub, .mul, .band, .bor, .xor, .shr, .shl, .lt, .le, .gt, .ge, .eq, .ne, .removed, .f64 => false,
            .get => !v.flags.raw,
            .div => !fp,
            .i64 => fp,
            else => true,
        };
        if (discard or fixed or calls or p.actions.contains(key(i, .retain)) or p.actions.contains(key(i, .release)) or p.actions.contains(key(i, .yes)) or p.actions.contains(key(i, .no))) try p.events.append(p.gpa, .{ .at = i, .fixed = fixed });
    }
}
