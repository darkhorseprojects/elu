const std = @import("std");
const R = @import("reduce.zig");
const Emit = @import("codegen/emit.zig");
const sys = @import("sys");
const host = @import("host");
const Arch = Emit.Target;
const gpa = std.heap.c_allocator;
const Task = @This();
const Str = []const u8;
pub const Tag = enum(u32) { done, yield, quantum, host, trap };
pub const Trap = enum(u32) { none, bounds, division, conversion, memory, stack, fuel, authority, assertion, byte };
pub const Step = extern struct { tag: Tag = .quantum, trap: Trap = .none, value: u64 = 0, request: u64 = 0 };
pub const Limits = extern struct { fuel: u64, memory: u64, auth: u64 };
pub const Program = struct {
    const Entry = struct { offset: u32, runnable: bool };
    source: Str,
    code: sys.Pages,
    root: u16,
    entries: []Entry,
    literals: []Str,
    refs: usize = 1,
    pub fn compile(source: Str, check: bool) !?*Program {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var r = try R.init(a, source);
        return build(&r, check);
    }
    pub fn build(r: *R, check: bool) !?*Program {
        const source = r.s.src;
        var e: Emit = .{ .gpa = r.gpa, .service = @intFromPtr(&service), .data_offset = @offsetOf(Allocation, "data"), .balance_offset = @offsetOf(Task, "counter") };
        try e.compile(r, check);
        if (check) return null;
        const id = r.m.main orelse return error.MissingMain;
        const pages = try sys.executable(e.x.buf.items);
        errdefer sys.release(pages);
        const lits = try gpa.alloc(Str, r.m.strings.items.len);
        errdefer gpa.free(lits);
        var count: usize = 0;
        errdefer for (lits[0..count]) |lit| gpa.free(lit);
        for (r.m.strings.items, 0..) |s, j| {
            lits[j] = try gpa.dupe(u8, s);
            count += 1;
        }
        const p = try gpa.create(Program);
        errdefer gpa.destroy(p);
        const entries = try gpa.alloc(Entry, r.m.funcs.items.len);
        errdefer gpa.free(entries);
        for (r.m.funcs.items, entries, 0..) |f, *slot, j| slot.* = .{ .offset = f.offset, .runnable = r.entry(@intCast(j)) };
        p.* = .{ .source = try gpa.dupe(u8, source), .code = pages, .root = id, .entries = entries, .literals = lits };
        return p;
    }
    pub fn release(p: *Program) void {
        p.refs -= 1;
        if (p.refs != 0) return;
        sys.release(p.code);
        for (p.literals) |lit| gpa.free(lit);
        gpa.free(p.literals);
        gpa.free(p.source);
        gpa.free(p.entries);
        gpa.destroy(p);
    }
};
pub const Allocation = struct {
    prev: ?*Allocation = null,
    next: ?*Allocation,
    child: ?*Task = null,
    links: u64 = 0,
    rc: u32 = 1,
    len: u32,
    cap: u32,
    width: u32,
    data: []u8,
    fn linked(o: *Allocation, i: usize) bool {
        return o.links == std.math.maxInt(u64) or (i < 64 and (o.links >> @intCast(i)) & 1 != 0);
    }
    pub fn get(o: *Allocation, i: usize) u64 {
        return if (o.width == 1) o.data[i] else std.mem.readInt(u64, o.data[i * 8 ..][0..8], .little);
    }
};
const Intrinsic = *const fn (u64) callconv(.c) u64;
const Turn = extern struct { quantum: u64, reply: u64 };
program: *Program,
entry: u16,
depth: u8 = 0,
limits: Limits,
fuel: u64,
slice: u64 = 0,
counter: u64 = 0,
used: u64 = 0,
head: ?*Allocation = null,
guest: usize,
caller: usize = 0,
stack: []align(16) usize,
stack_floor: usize = 0,
state: Step = .{},
reply: u64 = 0,
log: std.ArrayList(Turn) = .empty,
compile_request: ?struct { source: Str, limits: Limits } = null,
intrinsics: [64]?Intrinsic = @splat(null),

pub fn create(p: *Program, limits: Limits) !*Task {
    const stack = try gpa.alignedAlloc(usize, .@"16", 8192);
    errdefer gpa.free(stack);
    const t = try gpa.create(Task);
    t.* = .{ .program = p, .entry = p.root, .limits = limits, .fuel = limits.fuel, .guest = Arch.initial(stack, @intFromPtr(&start)), .stack = stack };
    p.refs += 1;
    return t;
}
pub fn destroy(t: *Task) void {
    while (t.head) |o| t.free(o);
    gpa.free(t.stack);
    t.log.deinit(gpa);
    t.program.release();
    gpa.destroy(t);
}
fn start(t: *Task) callconv(Arch.abi) noreturn {
    const main: *const fn (*Task) callconv(Arch.abi) u64 = @ptrCast(@alignCast(t.program.code.ptr + t.program.entries[t.entry].offset));
    const result = main(t);
    t.settle();
    t.suspendAt(.{ .tag = .done, .value = result });
    unreachable;
}
pub fn suspendAt(t: *Task, state: Step) void {
    t.state = state;
    Arch.swap(&t.guest, t.caller, t);
}
pub fn fail(t: *Task, trap: Trap) noreturn {
    t.suspendAt(.{ .tag = .trap, .trap = trap });
    unreachable;
}
pub fn step(t: *Task, quantum: u64, reply: u64) Step {
    if (t.state.tag == .done or t.state.tag == .trap or quantum == 0) return t.state;
    if (t.depth != 0) {
        if (t.limits.memory - t.used < @sizeOf(Turn)) {
            t.state = .{ .tag = .trap, .trap = .memory };
            return t.state;
        }
        t.used += @sizeOf(Turn);
    }
    t.log.append(gpa, .{ .quantum = quantum, .reply = reply }) catch {
        t.state = .{ .tag = .trap, .trap = .memory };
        return t.state;
    };
    t.slice = quantum;
    t.reply = reply;
    t.counter = t.window();
    while (true) {
        Arch.swap(&t.caller, t.guest, t);
        if (!host.compile(t)) break;
    }
    return t.state;
}
fn window(t: *Task) u64 {
    return @min(t.fuel, t.slice, std.math.maxInt(i64));
}
fn settle(t: *Task) void {
    const spent = t.window() -% t.counter;
    if (spent != 0) t.charge(spent);
}
fn charge(t: *Task, n: u64) void {
    var debt = n;
    while (debt != 0) {
        if (t.fuel == 0) t.fail(.fuel);
        if (t.slice == 0) t.suspendAt(.{ .tag = .quantum });
        const spent = @min(t.fuel, t.slice, debt);
        t.fuel -= spent;
        t.slice -= spent;
        debt -= spent;
    }
}
fn alloc(t: *Task, width: u32, n: u64) *Allocation {
    if (n > 0xffffffff) t.fail(.memory);
    const bytes = n * width;
    const cost = bytes + @sizeOf(Allocation);
    if (cost > t.limits.memory - t.used) t.fail(.memory);
    t.charge(bytes / 64);
    const o = gpa.create(Allocation) catch t.fail(.memory);
    const data = gpa.alloc(u8, bytes) catch {
        gpa.destroy(o);
        t.fail(.memory);
    };
    o.* = .{ .next = t.head, .len = @intCast(n), .cap = @intCast(n), .data = data, .width = width };
    if (t.head) |h| h.prev = o;
    t.head = o;
    t.used += cost;
    @memset(data, 0);
    return o;
}
fn retain(t: *Task, address: u64) u64 {
    const o: *Allocation = @ptrFromInt(address);
    if (o.rc == 0xffffffff) t.fail(.memory);
    o.rc += 1;
    return address;
}
fn release(t: *Task, address: u64) void {
    const o: *Allocation = @ptrFromInt(address);
    o.rc -= 1;
    if (o.rc != 0) return;
    if (o.links != 0) for (0..o.len) |i| if (o.linked(i)) {
        t.release(o.get(i));
    };
    t.free(o);
}
fn free(t: *Task, o: *Allocation) void {
    if (o.prev) |prev| prev.next = o.next else t.head = o.next;
    if (o.next) |next| next.prev = o.prev;
    if (o.child) |child| {
        t.used -= child.limits.memory + 65536 + @sizeOf(Task);
        t.fuel += child.fuel;
        child.destroy();
    }
    t.used -= @sizeOf(Allocation) + o.data.len;
    gpa.free(o.data);
    gpa.destroy(o);
}
fn resize(t: *Task, o: *Allocation, cap: u64) void {
    if (cap > 0xffffffff) t.fail(.memory);
    const bytes = cap * o.width;
    const live = t.used - o.data.len;
    if (bytes > t.limits.memory - live) t.fail(.memory);
    t.charge(bytes / 64);
    o.data = gpa.realloc(o.data, bytes) catch t.fail(.memory);
    t.used = live + bytes;
    o.cap = @intCast(cap);
}
fn service(t: *Task, a: u64, b: u64, c: u64, tag: u64) callconv(Arch.abi) u64 {
    t.settle();
    defer t.counter = t.window();
    if (tag == 254) return t.retain(a);
    if (tag == 255) {
        t.release(a);
        return 0;
    }
    const op: R.Op = @fromBackingInt(@truncate(tag));
    const aux = tag >> 16;
    switch (op) {
        .entry => {
            if (b < @intFromPtr(t.stack.ptr) + 32768) t.fail(.stack);
            t.charge(a);
        },
        .loop => {},
        .yield => {
            t.suspendAt(.{ .tag = .yield, .value = a });
            return t.reply;
        },
        .host => return host.dispatch(t, aux, a, b),
        .trap => t.fail(.assertion),
        .div, .rem => {
            const x: i64 = @bitCast(a);
            const y: i64 = @bitCast(b);
            if (y == 0 or (x == std.math.minInt(i64) and y == -1)) t.fail(.division);
            return @bitCast(if (op == .div) @divTrunc(x, y) else @rem(x, y));
        },
        .u8 => {
            if (a > 255) t.fail(.byte);
            return a;
        },
        .i64 => {
            const x: f64 = @bitCast(a);
            if (!(x >= -0x1p63 and x < 0x1p63)) t.fail(.conversion);
            return @bitCast(@as(i64, @intFromFloat(x)));
        },
        .literal => {
            const lit = t.program.literals[aux];
            const width: u32 = if (tag & 256 != 0) 8 else 1;
            const o = t.alloc(width, lit.len / width);
            @memcpy(o.data, lit);
            return @intFromPtr(o);
        },
        .bytes, .list => {
            const o = t.alloc(if (op == .bytes) 1 else 8, a);
            if (aux != 0) o.links = std.math.maxInt(u64);
            return @intFromPtr(o);
        },
        .closure => {
            const env = t.alloc(8, 9);
            std.mem.writeInt(u64, env.data[0..8], @intFromPtr(t.program.code.ptr) + t.program.entries[aux].offset, .little);
            return @intFromPtr(env);
        },
        .init_field => {
            const env: *Allocation = @ptrFromInt(a);
            const k = aux + 1;
            env.links |= c << @intCast(k);
            std.mem.writeInt(u64, env.data[k * 8 ..][0..8], b, .little);
            return a;
        },
        .spawn => {
            const handle = t.alloc(1, 0);
            const overhead = 65536 + @sizeOf(Task);
            const available = t.limits.memory - t.used;
            if (t.depth >= 16 or t.fuel <= 1 or (aux != 65535 and c & ~t.limits.auth != 0)) t.fail(.authority);
            if (available < overhead) t.fail(.memory);
            const policy: Limits = .{ .fuel = t.fuel - 1, .memory = available - overhead, .auth = t.limits.auth };
            const child = if (aux != 65535) blk: {
                if (a == 0 or a > policy.fuel or c & ~policy.auth != 0) t.fail(.authority);
                if (b > policy.memory) t.fail(.memory);
                const child = create(t.program, .{ .fuel = a, .memory = b, .auth = c }) catch t.fail(.memory);
                child.entry = @intCast(aux);
                child.depth = t.depth + 1;
                break :blk child;
            } else blk: {
                const img: *Allocation = @ptrFromInt(a);
                break :blk replay(img.data[0..img.len], policy, t) catch t.fail(.authority);
            };
            t.fuel -= child.limits.fuel;
            t.used += child.limits.memory + overhead;
            handle.child = child;
            return @intFromPtr(handle);
        },
        .save => {
            const handle: *Allocation = @ptrFromInt(a);
            const child = handle.child.?;
            const img = t.alloc(1, child.save(&.{}));
            _ = child.save(img.data);
            return @intFromPtr(img);
        },
        .node => {
            const o = t.alloc(8, b);
            o.links = c;
            const src: [*]const u8 = @ptrFromInt(a);
            @memcpy(o.data, src[0 .. b * 8]);
            return @intFromPtr(o);
        },
        .step => {
            const handle: *Allocation = @ptrFromInt(a);
            const result = handle.child.?.step(b, c);
            const o = t.alloc(8, 3);
            const fields = [_]u64{ @backingInt(result.tag), @backingInt(result.trap), result.value };
            @memcpy(o.data, std.mem.asBytes(&fields));
            return @intFromPtr(o);
        },
        .field, .capture => {
            const obj: *Allocation = @ptrFromInt(a);
            const k = aux + @intFromBool(op == .capture);
            return if (obj.linked(k)) t.retain(obj.get(k)) else obj.get(k);
        },
        .put, .pop => {
            var o: *Allocation = @ptrFromInt(a);
            if (if (op == .put) b > o.len else o.len == 0) t.fail(.bounds);
            if (o.rc > 1) {
                const clone = t.copy(o, 0, o.len, null);
                o.rc -= 1;
                o = clone;
            }
            if (op == .pop) {
                o.len -= 1;
                const removed: *u64 = @ptrFromInt(b);
                removed.* = o.get(o.len);
                if (o.cap >= 64 and o.len <= o.cap / 4) t.resize(o, o.cap / 2);
                return @intFromPtr(o);
            }
            if (o.width == 1 and c > 255) t.fail(.byte);
            if (b == o.len) {
                if (o.len == 0xffffffff) t.fail(.memory);
                if (o.len == o.cap) t.resize(o, @min(0xffffffff, @max(4, @as(u64, o.cap) * 2)));
                o.len += 1;
            } else if (o.links != 0) t.release(o.get(b));
            if (o.width == 1) o.data[b] = @intCast(c) else std.mem.writeInt(u64, o.data[b * 8 ..][0..8], c, .little);
            return @intFromPtr(o);
        },
        .get, .len, .slice, .join => {
            const o: *Allocation = @ptrFromInt(a);
            if (op == .len) return o.len;
            if (op == .join) return @intFromPtr(t.copy(o, 0, o.len, @ptrFromInt(b)));
            if (op == .slice) {
                if (b > c or c > o.len) t.fail(.bounds);
                return @intFromPtr(t.copy(o, b, c, null));
            }
            if (b >= o.len) t.fail(.bounds);
            return if (o.links != 0) t.retain(o.get(b)) else o.get(b);
        },
        else => unreachable,
    }
    return 0;
}

fn copy(t: *Task, o: *Allocation, from: usize, to: usize, tail: ?*Allocation) *Allocation {
    const size = to - from;
    const out = t.alloc(o.width, size + if (tail) |b| @as(usize, b.len) else 0);
    const split = size * o.width;
    @memcpy(out.data[0..split], o.data[from * o.width .. to * o.width]);
    if (tail) |b| @memcpy(out.data[split..], b.data[0 .. @as(usize, b.len) * b.width]);
    out.links = o.links;
    if (out.links != 0) for (0..out.len) |i| {
        _ = t.retain(out.get(i));
    };
    return out;
}
const magic = "ELUI\x01\x00\x00\x00";
pub fn save(t: *Task, buf: []u8) usize {
    const src = t.program.source;
    const n = 56 + src.len + t.log.items.len * 16;
    if (buf.len < n) return n;
    @memcpy(buf[0..8], magic);
    const limits = t.limits;
    for ([_]u64{ src.len, limits.fuel, limits.memory, limits.auth, t.log.items.len, t.entry }, 1..) |v, i| std.mem.writeInt(u64, buf[i * 8 ..][0..8], v, .little);
    @memcpy(buf[56..][0..src.len], src);
    for (t.log.items, 0..) |turn, i| {
        const at = 56 + src.len + i * 16;
        std.mem.writeInt(u64, buf[at..][0..8], turn.quantum, .little);
        std.mem.writeInt(u64, buf[at + 8 ..][0..8], turn.reply, .little);
    }
    return n;
}
pub fn restore(buf: Str, policy: Limits) !*Task {
    return replay(buf, policy, null);
}
fn replay(buf: Str, policy: Limits, parent: ?*Task) anyerror!*Task {
    const bad = error.InvalidImage;
    if (buf.len < 56 or !std.mem.eql(u8, buf[0..8], magic)) return bad;
    var fields: [6]u64 = undefined;
    for (&fields, 1..) |*v, i| v.* = std.mem.readInt(u64, buf[i * 8 ..][0..8], .little);
    const len, const fuel, const memory, const auth, const turns, const entry = fields;
    if (len > buf.len - 56 or (buf.len - 56 - len) % 16 != 0 or turns != (buf.len - 56 - len) / 16) return bad;
    if (fuel > policy.fuel or memory > policy.memory or auth & ~policy.auth != 0) return error.Authority;
    const src = buf[56..][0..len];
    const p = if (parent) |up| up.program else (try Program.compile(src, false)).?;
    defer if (parent == null) p.release();
    if (!std.mem.eql(u8, p.source, src) or entry >= p.entries.len or !p.entries[entry].runnable) return bad;
    const t = try create(p, .{ .fuel = fuel, .memory = memory, .auth = auth });
    errdefer t.destroy();
    t.entry = @intCast(entry);
    if (parent) |up| t.depth = up.depth + 1;
    for (0..turns) |i| {
        const at = 56 + len + i * 16;
        const q = std.mem.readInt(u64, buf[at..][0..8], .little);
        const reply = std.mem.readInt(u64, buf[at + 8 ..][0..8], .little);
        if (q == 0 or t.state.tag == .trap or t.state.tag == .done) return bad;
        _ = t.step(q, reply);
    }
    return t;
}

export fn elu_compile(src: [*]const u8, n: usize) ?*Program {
    return Program.compile(src[0..n], false) catch null;
}
export fn elu_program_free(p: *Program) void {
    p.release();
}
export fn elu_task(p: *Program, l: Limits) ?*Task {
    return create(p, l) catch null;
}
export fn elu_task_free(t: *Task) void {
    t.destroy();
}
export fn elu_register(t: *Task, id: u64, func: Intrinsic) bool {
    if (!host.permitted(t.limits.auth, id)) return false;
    t.intrinsics[id] = func;
    return true;
}
export fn elu_step(t: *Task, q: u64, reply: u64) Step {
    var result = t.step(q, reply);
    while (result.tag == .host and t.slice != 0 and q != 0) {
        const func = t.intrinsics[result.request] orelse break;
        result = t.step(t.slice, func(result.value));
    }
    return result;
}
export fn elu_save(t: *Task, out: ?[*]u8, n: usize) usize {
    return t.save(if (out) |ptr| ptr[0..n] else &.{});
}
export fn elu_restore(src: [*]const u8, n: usize, policy: Limits) ?*Task {
    return restore(src[0..n], policy) catch null;
}
