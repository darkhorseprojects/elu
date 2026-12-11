const std = @import("std");
const builtin = @import("builtin");
const elu = @import("elu");
const host = @import("host");
const pkg = host.pkg;
const ty = elu.ty;
const Pool = elu.Pool;

pub const panic = if (builtin.mode == .small) std.debug.no_panic else std.debug.FullPanic(std.debug.defaultPanic);

fn resolveDevTestType(rt: *elu.Runtime) !struct { test_ty: ty.TypeId, fn_fi: u32, fn_ty: ty.TypeId } {
    const dev_src = try host.stdSrc(rt.gpa, host.std_modules[host.std_modules.len - 1].src);
    defer rt.gpa.free(dev_src);
    const m = try rt.spawn(dev_src, .{});
    defer m.close();
    const res = try host.runMachine(m, host.DEFAULT_QUANTUM);
    if (res != .done) return error.TestFailed;
    const ctor_fi = rt.types.fieldIndex(res.done.ty, "test") orelse return error.TestFailed;
    const test_ty = rt.types.get(rt.types.get(res.done.ty).fields[ctor_fi].ty).inner;
    const td = rt.types.get(test_ty);
    if (td.kind != .node or td.fields.len == 0) return error.TestFailed;
    const fn_fi = rt.types.fieldIndex(test_ty, "test") orelse 0;
    return .{ .test_ty = test_ty, .fn_fi = fn_fi, .fn_ty = td.fields[fn_fi].ty };
}

const TestWalk = struct { rt: *const elu.Runtime, test_ty: ty.TypeId, fn_fi: u32, seen: *std.AutoHashMap(u64, void), out: *std.ArrayList(u64), alloc: std.mem.Allocator };
fn collectTests(cx: TestWalk, val: elu.Value) anyerror!void {
    if (!cx.rt.types.isRef(val.ty) or val.bits == 0 or !Pool.isLive(val.bits)) return;
    const h = Pool.hdr(val.bits);
    if (h.ty == cx.test_ty) {
        const cl = Pool.slots(val.bits)[cx.fn_fi];
        if (!Pool.isLive(cl)) return error.TestFailed;
        return cx.out.append(cx.alloc, cl);
    }
    if (cx.rt.types.get(h.ty).kind == .fn_type or (try cx.seen.getOrPut(val.bits)).found_existing) return;
    try cx.rt.types.forEachSlot(.ref, h.ty, h.length, Pool.payload(h), cx, struct {
        fn cb(c: TestWalk, sl: *u64, st: ty.TypeId) anyerror!void {
            try collectTests(c, .{ .ty = st, .bits = sl.* });
        }
    }.cb);
}

pub fn runInFileTests(rt: *elu.Runtime, src: []const u8, origin: []const u8) !u64 {
    const info = try resolveDevTestType(rt);
    const m = try rt.spawn(src, .{ .compile = .{ .origin = origin } });
    defer m.close();
    const res = try host.runMachine(m, host.DEFAULT_QUANTUM);
    if (res != .done) return error.TestFailed;
    var seen = std.AutoHashMap(u64, void).init(rt.gpa);
    defer seen.deinit();
    var cls: std.ArrayList(u64) = .empty;
    defer cls.deinit(rt.gpa);
    try collectTests(.{ .rt = rt, .test_ty = info.test_ty, .fn_fi = info.fn_fi, .seen = &seen, .out = &cls, .alloc = rt.gpa }, res.done);
    for (cls.items) |cl| Pool.retain(cl);
    defer for (cls.items) |cl| m.activePool().release(&rt.types, cl);
    for (cls.items) |cl| {
        if (!Pool.isLive(cl)) return error.TestFailed;
        try m.resetAndPush(@ptrFromInt(Pool.slots(cl)[0]), cl, &.{});
        const tr = try host.runMachine(m, host.DEFAULT_QUANTUM);
        if (tr != .done or tr.done.ty != ty.BOOL or tr.done.bits == 0) return error.TestFailed;
    }
    return cls.items.len;
}

fn formatValue(rt: *elu.Runtime, v: elu.Value, w: *std.Io.Writer, depth: usize) !void {
    if (depth > 8) return w.writeAll("...");
    const d = rt.types.get(v.ty);
    switch (d.kind) {
        .unit, .never => try w.writeAll("nil"),
        .bool => try w.writeAll(if (v.bits != 0) "true" else "false"),
        .int => if (d.signed) try w.print("{d}", .{@as(i64, @bitCast(v.bits))}) else try w.print("{d}", .{v.bits}),
        .float => try w.print("{d}", .{if (d.bits == 32) @as(f64, @as(f32, @bitCast(@as(u32, @truncate(v.bits))))) else @as(f64, @bitCast(v.bits))}),
        .symbol => if (v.bits < rt.symCount()) try w.print(":{s}", .{rt.sym(@intCast(v.bits))}) else try w.print(":{d}", .{v.bits}),
        .handle => try w.print("<handle {d}>", .{v.bits}),
        .opt => if (v.bits == 0) try w.writeAll("nil") else try formatValue(rt, .{ .ty = d.inner, .bits = if (rt.types.isBoxedOpt(v.ty)) Pool.slots(v.bits)[0] else v.bits }, w, depth),
        .any => try formatValue(rt, .{ .ty = Pool.hdr(v.bits).length, .bits = Pool.slots(v.bits)[0] }, w, depth),
        .@"union" => {
            const tag = Pool.hdr(v.bits).length;
            if (tag < d.fields.len) {
                try w.print("[:{s}", .{d.fields[tag].name});
                if (d.fields[tag].ty != ty.UNIT) {
                    try w.writeByte(' ');
                    try formatValue(rt, .{ .ty = d.fields[tag].ty, .bits = Pool.slots(v.bits)[0] }, w, depth + 1);
                }
                try w.writeByte(']');
            } else try w.writeAll("<union>");
        },
        .fn_type => try w.writeAll("<fn>"),
        .node => {
            if (v.ty == ty.BYTES) {
                const bs = Pool.bytes(v.bits);
                if (depth == 0) try w.writeAll(bs) else if (std.unicode.utf8ValidateSlice(bs)) try w.print("\"{s}\"", .{bs}) else {
                    try w.writeByte('[');
                    const n = @min(bs.len, 16);
                    for (0..n) |i| {
                        if (i > 0) try w.writeByte(' ');
                        try w.print("{d}", .{bs[i]});
                    }
                    if (bs.len > n) try w.writeAll(" ...");
                    try w.writeByte(']');
                }
                return;
            }
            try w.writeByte('[');
            const h = Pool.hdr(v.bits);
            if (d.fields.len > 0) {
                for (d.fields, 0..) |f, i| {
                    if (i > 0) try w.writeByte(' ');
                    if (f.name.len > 0) try w.print(":{s} ", .{f.name});
                    try formatValue(rt, .{ .ty = f.ty, .bits = Pool.slots(v.bits)[i] }, w, depth + 1);
                }
            } else {
                const n = @min(@as(usize, h.length), 16);
                for (0..n) |i| {
                    if (i > 0) try w.writeByte(' ');
                    try formatValue(rt, .{ .ty = d.inner, .bits = elu.readPacked(&rt.types, d.inner, Pool.payload(h), i) }, w, depth + 1);
                }
                if (h.length > n) try w.writeAll(" ...");
            }
            try w.writeByte(']');
        },
    }
}

fn printState(rt: *elu.Runtime, m: *const elu.Machine, w: ?*std.Io.Writer, res: elu.State) bool {
    switch (res) {
        .done => |v| {
            if (w) |ow| if (v.ty != ty.UNIT) {
                formatValue(rt, v, ow, 0) catch {};
                ow.writeByte('\n') catch {};
            };
            return true;
        },
        .failed => |fi| if (w) |ow| {
            ow.print("fail: {s}\n", .{fi.reason}) catch {};
            m.formatStackTrace(ow) catch {};
        },
        else => if (w) |ow| {
            ow.writeAll("yield\n") catch {};
        },
    }
    return false;
}

pub const ReplSession = struct {
    rt: *elu.Runtime,
    gpa: std.mem.Allocator,
    m: *elu.Machine,
    type_defs: std.ArrayList(u8) = .empty,
    fields: std.ArrayList(ty.Field) = .empty,
    env_ty: ty.TypeId = ty.UNIT,
    env_ptr: u64 = 0,

    pub fn init(rt: *elu.Runtime, gpa: std.mem.Allocator) !ReplSession {
        return .{ .rt = rt, .gpa = gpa, .m = try elu.Machine.init(rt, .{}, std.math.maxInt(u64)) };
    }
    pub fn deinit(self: *ReplSession) void {
        if (self.env_ptr != 0) self.m.activePool().release(&self.rt.types, self.env_ptr);
        for (self.fields.items) |f| self.gpa.free(f.name);
        self.fields.deinit(self.gpa);
        self.type_defs.deinit(self.gpa);
        self.m.close();
    }
    pub fn evalLine(self: *ReplSession, line: []const u8, w: ?*std.Io.Writer) !void {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return;
        const is_type = std.mem.startsWith(u8, trimmed, "[type ");
        const is_let = std.mem.startsWith(u8, trimmed, "[let ");
        var prog: std.ArrayList(u8) = .empty;
        defer prog.deinit(self.gpa);
        var bind_name: []const u8 = "";
        if (is_let) {
            const rest = std.mem.trimStart(u8, trimmed[5..], " \t");
            bind_name = rest[0..(std.mem.indexOfAny(u8, rest, " \t\r\n[") orelse return error.SyntaxError)];
            try prog.print(self.gpa, "{s}\n{s}\n{s}", .{ self.type_defs.items, trimmed, bind_name });
        } else try prog.print(self.gpa, "{s}\n{s}{s}", .{ self.type_defs.items, trimmed, if (is_type) "\nnil" else "" });
        try self.m.eval(
            prog.items,
            .{ .env = if (self.env_ptr != 0) .{ .live = self.env_ty } else .none },
            if (self.env_ptr != 0) &.{.{ .ty = self.env_ty, .bits = self.env_ptr }} else &.{},
        );
        const res = try host.runMachine(self.m, host.DEFAULT_QUANTUM);
        if (res != .done or (!is_type and !is_let)) {
            _ = printState(self.rt, self.m, w, res);
            return;
        }
        if (is_type) return self.type_defs.print(self.gpa, "\n{s}", .{trimmed});
        const idx = for (self.fields.items, 0..) |fld, i| {
            if (std.mem.eql(u8, fld.name, bind_name)) break i;
        } else null;
        const n = self.fields.items.len + @as(usize, if (idx == null) 1 else 0);
        if (idx == null) try self.fields.ensureUnusedCapacity(self.gpa, 1);
        const new_name: ?[]u8 = if (idx == null) try self.gpa.dupe(u8, bind_name) else null;
        errdefer if (new_name) |nm| self.gpa.free(nm);
        const tmp_fields = try self.gpa.alloc(ty.Field, n);
        defer self.gpa.free(tmp_fields);
        const tmp_vals = try self.gpa.alloc(elu.Value, n);
        defer self.gpa.free(tmp_vals);
        for (self.fields.items, 0..) |fld, i| {
            tmp_fields[i] = fld;
            tmp_vals[i] = .{ .ty = fld.ty, .bits = Pool.slots(self.env_ptr)[i] };
        }
        const ti = idx orelse (n - 1);
        tmp_fields[ti] = .{ .name = if (idx) |i| self.fields.items[i].name else new_name.?, .ty = res.done.ty };
        tmp_vals[ti] = res.done;
        const nty = try self.rt.types.intern(.node, tmp_fields, ty.UNIT);
        const np = try self.m.allocSlots(nty, tmp_vals);
        if (self.env_ptr != 0) self.m.activePool().release(&self.rt.types, self.env_ptr);
        if (idx) |i| self.fields.items[i].ty = res.done.ty else self.fields.appendAssumeCapacity(.{ .name = new_name.?, .ty = res.done.ty });
        self.env_ptr = np;
        self.env_ty = nty;
    }
};

fn runFileOrExpr(rt: *elu.Runtime, io: std.Io, arena: std.mem.Allocator, target: []const u8, w: *std.Io.Writer) u8 {
    var origin: []const u8 = "<main>";
    const src = if (std.Io.Dir.cwd().readFileAlloc(io, target, arena, .limited(host.MAX_SRC_BYTES))) |s| blk: {
        origin = target;
        break :blk s;
    } else |_| target;
    const m = rt.spawn(src, .{ .compile = .{ .origin = origin } }) catch |err| {
        rt.diag.format(src, w, @errorName(err)) catch {};
        return 1;
    };
    defer m.close();
    return if (printState(rt, m, w, host.runMachine(m, host.DEFAULT_QUANTUM * 10) catch return 1)) 0 else 1;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var gpa_state: std.heap.DebugAllocator(.{ .safety = builtin.mode == .debug }) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = init.args.toSlice(arena) catch return 1;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var rt = elu.Runtime.init(gpa) catch return 1;
    defer rt.deinit();
    var hc: host.HostCtx = .{ .io = io, .gpa = gpa, .argv = args, .environ = init.environ };
    defer hc.deinit();
    host.registerAll(&rt, &hc) catch return 1;

    var wbuf: [512]u8 = undefined;
    var out_w: std.Io.File.Writer = .initStreaming(.stdout(), io, &wbuf);
    const w = &out_w.interface;
    defer w.flush() catch {};

    if (args.len <= 1) {
        w.print("elu " ++ @import("elu_package").version ++ " (Zig {s})\nusage: elu [file.elu | expr | run [args...] | init [name] | add <name> <url|path> [--rev <sha>] | fetch | repl | test [file.elu]]\n", .{builtin.zig_version_string}) catch {};
        return 0;
    }
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "init")) {
        pkg.cmdInit(io, arena, if (args.len > 2) args[2] else null, w) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, cmd, "fetch")) {
        pkg.cmdFetch(&rt, &hc, arena, w) catch |err| {
            w.print("elu fetch: {s}\n", .{@errorName(err)}) catch {};
            return 1;
        };
        return 0;
    }
    if (std.mem.eql(u8, cmd, "add")) {
        pkg.cmdAdd(&rt, &hc, arena, args[2..], w) catch |err| {
            w.print("elu add: {s}\n", .{@errorName(err)}) catch {};
            return 1;
        };
        return 0;
    }
    if (std.mem.eql(u8, cmd, "run")) {
        const man = pkg.loadManifest(&rt, &hc, arena, ".") catch {
            w.writeAll("elu run: cannot read pkg.elu\n") catch {};
            return 1;
        };
        var run_args: std.ArrayList([]const u8) = .empty;
        run_args.append(arena, args[0]) catch return 1;
        run_args.append(arena, man.entry) catch return 1;
        for (args[2..]) |a| run_args.append(arena, a) catch return 1;
        hc.argv = run_args.items;
        return runFileOrExpr(&rt, io, arena, man.entry, w);
    }
    if (std.mem.eql(u8, cmd, "repl")) {
        var sess = ReplSession.init(&rt, gpa) catch return 1;
        defer sess.deinit();
        while (true) {
            w.writeAll("elu> ") catch {};
            w.flush() catch {};
            const raw_line = (hc.readStdinLine(gpa) catch break) orelse break;
            defer gpa.free(raw_line);
            const line = std.mem.trim(u8, raw_line, " \t\r\n");
            if (line.len == 0) continue;
            if (std.mem.eql(u8, line, ":quit")) break;
            sess.evalLine(line, w) catch |err| {
                rt.diag.format(line, w, @errorName(err)) catch {};
            };
            w.flush() catch {};
        }
        return 0;
    }
    if (std.mem.eql(u8, cmd, "test")) {
        if (args.len > 2) {
            const src = std.Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(host.MAX_SRC_BYTES)) catch {
                w.print("elu test: cannot read {s}\n", .{args[2]}) catch {};
                return 1;
            };
            const n = runInFileTests(&rt, src, args[2]) catch {
                w.writeAll("elu test: failed\n") catch {};
                return 1;
            };
            w.print("elu test {s}: ok ({d} in-file tests passed)\n", .{ args[2], n }) catch {};
            return 0;
        }
        var total: u64 = 0;
        for (host.std_modules) |mod| {
            const msrc = host.stdSrc(arena, mod.src) catch return 1;
            total += runInFileTests(&rt, msrc, mod.name) catch {
                w.print("elu test: failed in std/{s}\n", .{mod.name}) catch {};
                return 1;
            };
        }
        w.print("elu test: ok ({d} std modules, {d} in-file tests passed)\n", .{ host.std_modules.len, total }) catch {};
        return 0;
    }
    return runFileOrExpr(&rt, io, arena, cmd, w);
}
