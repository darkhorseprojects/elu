const std = @import("std");
const builtin = @import("builtin");
const elu = @import("elu");
pub const c_api = @import("c_api");
const ty = elu.ty;
const Pool = elu.Pool;

pub const panic = if (builtin.mode == .small) std.debug.no_panic else std.debug.FullPanic(std.debug.defaultPanic);
pub const StdModule = struct { name: []const u8, src: []const u8 };
pub const loadExtension = c_api.loadExtension;
const DEFAULT_QUANTUM: u64 = 10_000_000;
const MAX_SRC_BYTES: usize = 4 * 1024 * 1024;

pub const std_modules = blk: {
    const names = [_][]const u8{ "iter", "list", "map", "bytes", "text", "json", "math", "crypto", "fs", "net", "http", "sys", "task", "pkg", "cli", "dev" };
    var out: [names.len]StdModule = undefined;
    for (names, 0..) |n, i| out[i] = .{ .name = n, .src = @embedFile("std_" ++ n) };
    break :blk out;
};
pub fn stdSrc(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < data.len) {
        const t = data[i];
        i += 1;
        if (t < 0x80) {
            const n = @as(usize, t) + 1;
            try out.appendSlice(alloc, data[i .. i + n]);
            i += n;
        } else {
            const l = @as(usize, (t >> 3) & 15) + 3;
            const d = ((@as(usize, t & 7) << 8) | data[i]) + 1;
            i += 1;
            for (0..l) |_| try out.append(alloc, out.items[out.items.len - d]);
        }
    }
    return out.toOwnedSlice(alloc);
}

const NetHandle = struct {
    hc: *HostCtx,
    kind: union(enum(u8)) {
        stream: struct { s: std.Io.net.Stream, rbuf: [4096]u8 = undefined, rdr: ?std.Io.net.Stream.Reader = null },
        server: std.Io.net.Server,
    },
    fn closeRaw(p: *anyopaque) callconv(.c) void {
        const self: *NetHandle = @ptrCast(@alignCast(p));
        switch (self.kind) {
            .stream => |*st| st.s.close(self.hc.io),
            .server => |*sv| sv.deinit(self.hc.io),
        }
        self.hc.gpa.destroy(self);
    }
};

pub const HostCtx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    argv: []const []const u8 = &.{},
    environ: std.process.Environ = .empty,
    fs_read_bit: elu.Grants = 0,
    stdin_mu: std.Io.Mutex = .init,
    stdin_buf: [4096]u8 = undefined,
    stdin_rdr: ?std.Io.File.Reader = null,

    pub fn readStdinLine(self: *HostCtx, alloc: std.mem.Allocator) !?[]u8 {
        self.stdin_mu.lock(self.io) catch return null;
        defer self.stdin_mu.unlock(self.io);
        if (self.stdin_rdr == null) self.stdin_rdr = .init(.stdin(), self.io, &self.stdin_buf);
        const line = (self.stdin_rdr.?.interface.takeDelimiter('\n') catch null) orelse return null;
        return try alloc.dupe(u8, line);
    }
    fn allocNet(self: *HostCtx, m: *elu.Machine, nh: NetHandle) !u64 {
        const ptr = try self.gpa.create(NetHandle);
        ptr.* = nh;
        return m.allocHostHandle(.{ .ptr = @ptrCast(ptr), .close_fn = NetHandle.closeRaw, .tag = @backingInt(ptr.kind) }) catch |e| {
            NetHandle.closeRaw(@ptrCast(ptr));
            return e;
        };
    }
};

fn resolveIpAddr(io: std.Io, host: []const u8, port: u16) !std.Io.net.IpAddress {
    if (std.Io.net.IpAddress.parse(host, port)) |a| return a else |_| {}
    if (std.mem.eql(u8, host, "localhost")) return std.Io.net.IpAddress.parse("127.0.0.1", port);
    const hn = std.Io.net.HostName.init(host) catch return error.InvalidAddress;
    var qbuf: [16]std.Io.net.HostName.LookupResult = undefined;
    var q: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&qbuf);
    hn.lookup(io, &q, .{ .port = port }) catch return error.InvalidAddress;
    while (q.getOne(io)) |item| switch (item) {
        .address => |a| return a,
        .canonical_name => {},
    } else |_| return error.InvalidAddress;
}

const HostOp = enum { fs_read, fs_write, fs_exists, fs_mkdir, fs_remove, fs_rename, fs_stat, sha256, entropy, write, read_line, args, env, now, mono, sleep, proc, net_connect, net_listen, net_accept, net_read, net_write, net_read_bytes, net_write_bytes, net_close };
fn okBool(res: anytype) elu.Value {
    return .{ .ty = ty.BOOL, .bits = @intFromBool(if (res) |_| true else |_| false) };
}

fn hOp(comptime k: HostOp) elu.HostFn {
    return struct {
        fn call(p: *anyopaque, m: *elu.Machine, a: []const elu.Value) !elu.Value {
            const hc: *HostCtx = @ptrCast(@alignCast(p));
            const cwd = std.Io.Dir.cwd();
            const B = elu.Runtime.borrowBytes;
            return switch (k) {
                .fs_read => blk: {
                    const data = try cwd.readFileAlloc(hc.io, try B(m, a[0]), hc.gpa, .limited(@intCast(m.availHeapBudget())));
                    defer hc.gpa.free(data);
                    try m.chargeFuel(1 + data.len / 64);
                    break :blk .{ .ty = ty.TEXT, .bits = try m.allocBytes(ty.TEXT, data) };
                },
                .fs_stat => .{ .ty = ty.I64, .bits = @bitCast(if (cwd.statFile(hc.io, try B(m, a[0]), .{})) |st| @as(i64, @intCast(st.size)) else |_| -1) },
                .fs_exists => okBool(cwd.statFile(hc.io, try B(m, a[0]), .{})),
                .fs_write => blk: {
                    const d = try B(m, a[1]);
                    try m.chargeFuel(1 + d.len / 64);
                    break :blk okBool(cwd.writeFile(hc.io, .{ .sub_path = try B(m, a[0]), .data = d }));
                },
                .fs_mkdir => okBool(cwd.createDirPath(hc.io, try B(m, a[0]))),
                .fs_remove => okBool(cwd.deleteFile(hc.io, try B(m, a[0]))),
                .fs_rename => okBool(std.Io.Dir.rename(cwd, try B(m, a[0]), cwd, try B(m, a[1]), hc.io)),
                .sha256 => blk: {
                    const data = try B(m, a[0]);
                    try m.chargeFuel(1 + data.len / 32);
                    var d: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(data, &d, .{});
                    break :blk .{ .ty = ty.TEXT, .bits = try m.allocBytes(ty.TEXT, &std.fmt.bytesToHex(d, .lower)) };
                },
                .entropy => blk: {
                    if (a[0].bits > m.availHeapBudget() or a[0].bits > std.math.maxInt(u32)) return error.MemoryExhausted;
                    const n: usize = @intCast(a[0].bits);
                    try m.chargeFuel(1 + n / 32);
                    const nt = try m.rt.types.internNode(ty.U8);
                    const h = try m.allocObj(nt, @intCast(n), n);
                    hc.io.random(Pool.payload(h)[0..n]);
                    break :blk .{ .ty = nt, .bits = @intFromPtr(h) };
                },
                .write => blk: {
                    var buf: [512]u8 = undefined;
                    var w: std.Io.File.Writer = .initStreaming(.stdout(), hc.io, &buf);
                    w.interface.writeAll(try B(m, a[0])) catch {};
                    w.interface.flush() catch {};
                    break :blk .{ .ty = ty.UNIT };
                },
                .read_line => blk: {
                    const owned = try hc.readStdinLine(hc.gpa);
                    defer if (owned) |s| hc.gpa.free(s);
                    const line = std.mem.trimEnd(u8, owned orelse "", "\r");
                    try m.chargeFuel(1 + line.len / 64);
                    break :blk .{ .ty = ty.TEXT, .bits = try m.allocBytes(ty.TEXT, line) };
                },
                .args => blk: {
                    try m.chargeFuel(1 + hc.argv.len);
                    const nt = try m.rt.types.internNode(ty.TEXT);
                    const ptr = @intFromPtr(try m.allocObj(nt, @intCast(hc.argv.len), hc.argv.len * 8));
                    for (hc.argv, 0..) |arg, i| Pool.slots(ptr)[i] = try m.allocBytes(ty.TEXT, arg);
                    break :blk .{ .ty = nt, .bits = ptr };
                },
                .env => .{ .ty = ty.TEXT, .bits = try m.allocBytes(ty.TEXT, if (builtin.os.tag != .windows) hc.environ.getPosix(try B(m, a[0])) orelse "" else "") },
                .now => .{ .ty = ty.U64, .bits = @intCast(std.Io.Clock.real.now(hc.io).nanoseconds) },
                .mono => .{ .ty = ty.U64, .bits = @intCast(std.Io.Clock.awake.now(hc.io).nanoseconds) },
                .sleep => blk: {
                    try m.chargeFuel(1 + a[0].bits / 1_000_000);
                    hc.io.sleep(.fromNanoseconds(@intCast(a[0].bits)), .awake) catch {};
                    break :blk .{ .ty = ty.UNIT };
                },
                .proc => blk: {
                    try m.chargeFuel(100);
                    const argv: []const []const u8 = if (builtin.os.tag == .windows) &.{ "cmd", "/C", try B(m, a[0]) } else &.{ "/bin/sh", "-c", try B(m, a[0]) };
                    var ch = std.process.spawn(hc.io, .{ .argv = argv }) catch break :blk .{ .ty = ty.I64, .bits = @bitCast(@as(i64, -1)) };
                    const code: i64 = switch (ch.wait(hc.io) catch break :blk .{ .ty = ty.I64, .bits = @bitCast(@as(i64, -1)) }) {
                        .exited => |c| c,
                        else => -1,
                    };
                    break :blk .{ .ty = ty.I64, .bits = @bitCast(code) };
                },
                .net_connect, .net_listen => blk: {
                    const addr = try resolveIpAddr(hc.io, try B(m, a[0]), @truncate(a[1].bits));
                    const nh: NetHandle = if (k == .net_listen) .{ .hc = hc, .kind = .{ .server = try addr.listen(hc.io, .{ .reuse_address = true }) } } else .{ .hc = hc, .kind = .{ .stream = .{ .s = try addr.connect(hc.io, .{ .mode = .stream }) } } };
                    break :blk .{ .ty = ty.HANDLE, .bits = try hc.allocNet(m, nh) };
                },
                .net_accept => blk: {
                    const nh: *NetHandle = @ptrCast(@alignCast(try m.getHostHandle(a[0].bits, 1)));
                    break :blk .{ .ty = ty.HANDLE, .bits = try hc.allocNet(m, .{ .hc = hc, .kind = .{ .stream = .{ .s = try nh.kind.server.accept(hc.io) } } }) };
                },
                .net_read, .net_read_bytes => blk: {
                    const nh: *NetHandle = @ptrCast(@alignCast(try m.getHostHandle(a[0].bits, 0)));
                    const st = &nh.kind.stream;
                    if (st.rdr == null) st.rdr = st.s.reader(hc.io, &st.rbuf);
                    const want = @min(@as(usize, @intCast(a[1].bits)), @as(usize, @intCast(m.availHeapBudget())));
                    const buf = try hc.gpa.alloc(u8, want);
                    defer hc.gpa.free(buf);
                    const n = st.rdr.?.interface.readSliceShort(buf) catch return error.ReadFailed;
                    try m.chargeFuel(1 + n / 64);
                    const rty = if (k == .net_read) ty.TEXT else try m.rt.types.internNode(ty.U8);
                    break :blk .{ .ty = rty, .bits = try m.allocBytes(rty, buf[0..n]) };
                },
                .net_write, .net_write_bytes => blk: {
                    const nh: *NetHandle = @ptrCast(@alignCast(try m.getHostHandle(a[0].bits, 0)));
                    const data = try B(m, a[1]);
                    try m.chargeFuel(1 + data.len / 64);
                    var wbuf: [4096]u8 = undefined;
                    var wr = nh.kind.stream.s.writer(hc.io, &wbuf);
                    const rc: i64 = if (wr.interface.writeAll(data)) |_| (if (wr.interface.flush()) |_| @as(i64, @intCast(data.len)) else |_| -1) else |_| -1;
                    break :blk .{ .ty = ty.I64, .bits = @bitCast(rc) };
                },
                .net_close => blk: {
                    _ = try m.getHostHandle(a[0].bits, null);
                    m.reclaimHandle(a[0].bits);
                    break :blk .{ .ty = ty.UNIT };
                },
            };
        }
    }.call;
}

fn resolveSource(p: *anyopaque, space: []const u8, name: []const u8, grants: elu.Grants, alloc: std.mem.Allocator) ?[]const u8 {
    if (std.mem.eql(u8, space, "std")) {
        for (std_modules) |mod| if (std.mem.eql(u8, mod.name, name)) return stdSrc(alloc, mod.src) catch null;
        return null;
    }
    const hc: *HostCtx = @ptrCast(@alignCast(p));
    if (!std.mem.eql(u8, space, "file") or (grants & hc.fs_read_bit) == 0) return null;
    return std.Io.Dir.cwd().readFileAlloc(hc.io, name, alloc, .limited(MAX_SRC_BYTES)) catch null;
}

pub fn registerAll(rt: *elu.Runtime, hc: *HostCtx) !void {
    const u8v = try rt.types.internNode(ty.U8);
    const txtv = try rt.types.internNode(ty.TEXT);
    const entries = .{
        .{ "fs/read", &[_]ty.TypeId{ty.TEXT}, ty.TEXT, .fs_read },                         .{ "fs/write", &[_]ty.TypeId{ ty.TEXT, ty.TEXT }, ty.BOOL, .fs_write },
        .{ "fs/exists", &[_]ty.TypeId{ty.TEXT}, ty.BOOL, .fs_exists },                     .{ "fs/mkdir", &[_]ty.TypeId{ty.TEXT}, ty.BOOL, .fs_mkdir },
        .{ "fs/remove", &[_]ty.TypeId{ty.TEXT}, ty.BOOL, .fs_remove },                     .{ "fs/rename", &[_]ty.TypeId{ ty.TEXT, ty.TEXT }, ty.BOOL, .fs_rename },
        .{ "fs/stat-size", &[_]ty.TypeId{ty.TEXT}, ty.I64, .fs_stat },                     .{ "crypto/sha256", &[_]ty.TypeId{ty.TEXT}, ty.TEXT, .sha256 },
        .{ "sys/entropy", &[_]ty.TypeId{ty.U64}, u8v, .entropy },                          .{ "sys/write", &[_]ty.TypeId{ty.TEXT}, ty.UNIT, .write },
        .{ "sys/read-line", &[_]ty.TypeId{}, ty.TEXT, .read_line },                        .{ "sys/args", &[_]ty.TypeId{}, txtv, .args },
        .{ "sys/env", &[_]ty.TypeId{ty.TEXT}, ty.TEXT, .env },                             .{ "sys/now", &[_]ty.TypeId{}, ty.U64, .now },
        .{ "sys/monotonic", &[_]ty.TypeId{}, ty.U64, .mono },                              .{ "sys/sleep", &[_]ty.TypeId{ty.U64}, ty.UNIT, .sleep },
        .{ "net/connect", &[_]ty.TypeId{ ty.TEXT, ty.U16 }, ty.HANDLE, .net_connect },     .{ "net/listen", &[_]ty.TypeId{ ty.TEXT, ty.U16 }, ty.HANDLE, .net_listen },
        .{ "net/accept", &[_]ty.TypeId{ty.HANDLE}, ty.HANDLE, .net_accept },               .{ "net/read", &[_]ty.TypeId{ ty.HANDLE, ty.U64 }, ty.TEXT, .net_read },
        .{ "net/write", &[_]ty.TypeId{ ty.HANDLE, ty.TEXT }, ty.I64, .net_write },         .{ "net/read-bytes", &[_]ty.TypeId{ ty.HANDLE, ty.U64 }, u8v, .net_read_bytes },
        .{ "net/write-bytes", &[_]ty.TypeId{ ty.HANDLE, u8v }, ty.I64, .net_write_bytes }, .{ "net/close", &[_]ty.TypeId{ty.HANDLE}, ty.UNIT, .net_close },
        .{ "proc/run", &[_]ty.TypeId{ty.TEXT}, ty.I64, .proc },
    };
    inline for (entries) |e| {
        var fs: [4]ty.Field = undefined;
        for (e[1], 0..) |pt, i| fs[i] = .{ .ty = pt };
        const id = try rt.registerAuthority(e[0], try rt.types.intern(.fn_type, fs[0..e[1].len], e[2]), hOp(e[3]), @ptrCast(hc));
        if (e[3] == .fs_read) hc.fs_read_bit = @as(elu.Grants, 1) << @intCast(id);
    }
    rt.src_resolver = resolveSource;
    rt.src_ctx = @ptrCast(hc);
}

pub fn runMachine(m: *elu.Machine, quantum: u64) !elu.State {
    var reply: ?elu.Value = null;
    while (true) {
        const res = try m.advance(quantum, reply);
        reply = null;
        switch (res) {
            .ready => continue,
            .yield => reply = m.dispatchYield() catch return m.state,
            else => return res,
        }
    }
}

fn runMachineTask(m: *elu.Machine, quantum: u64, err_out: *?anyerror) void {
    _ = runMachine(m, quantum) catch |e| {
        err_out.* = e;
    };
}

pub fn runAll(io: std.Io, alloc: std.mem.Allocator, machines: []*elu.Machine, quantum: u64) !void {
    if (machines.len == 0) return;
    if (machines.len == 1) {
        _ = try runMachine(machines[0], quantum);
        return;
    }
    const errs = try alloc.alloc(?anyerror, machines.len);
    defer alloc.free(errs);
    @memset(errs, null);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (machines, 0..) |m, i| group.async(io, runMachineTask, .{ m, quantum, &errs[i] });
    try group.await(io);
    for (errs) |e| if (e) |err| return err;
}

fn resolveDevTestType(rt: *elu.Runtime) !struct { test_ty: ty.TypeId, fn_fi: u32, fn_ty: ty.TypeId } {
    const dev_src = try stdSrc(rt.gpa, @embedFile("std_dev"));
    defer rt.gpa.free(dev_src);
    const m = try rt.spawn(dev_src, .{});
    defer m.close();
    const res = try runMachine(m, DEFAULT_QUANTUM);
    if (res != .done) return error.TestFailed;
    const ctor_fi = rt.types.fieldIndex(res.done.ty, "test") orelse return error.TestFailed;
    const test_ty = rt.types.get(rt.types.get(res.done.ty).fields[ctor_fi].ty).inner;
    const td = rt.types.get(test_ty);
    if (td.kind != .node or td.fields.len == 0) return error.TestFailed;
    const fn_fi = rt.types.fieldIndex(test_ty, "test") orelse 0;
    return .{ .test_ty = test_ty, .fn_fi = fn_fi, .fn_ty = td.fields[fn_fi].ty };
}

fn collectTests(rt: *const elu.Runtime, m: *const elu.Machine, val: elu.Value, test_ty: ty.TypeId, fn_fi: u32, seen: *std.AutoHashMap(u64, void), out: *std.ArrayList(u64), alloc: std.mem.Allocator) !void {
    if (!rt.types.isRef(val.ty) or val.bits == 0 or !Pool.isLive(val.bits)) return;
    if (val.ty == test_ty) {
        const cl = Pool.slots(val.bits)[fn_fi];
        if (!Pool.isLive(cl)) return error.TestFailed;
        try out.append(alloc, cl);
        return;
    }
    if ((try seen.getOrPut(val.bits)).found_existing) return;
    const d = rt.types.get(val.ty);
    switch (d.kind) {
        .any => try collectTests(rt, m, .{ .ty = Pool.hdr(val.bits).length, .bits = Pool.slots(val.bits)[0] }, test_ty, fn_fi, seen, out, alloc),
        .opt => try collectTests(rt, m, .{ .ty = d.inner, .bits = if (rt.types.isBoxedOpt(val.ty)) Pool.slots(val.bits)[0] else val.bits }, test_ty, fn_fi, seen, out, alloc),
        .node => if (d.fields.len > 0) {
            for (d.fields, 0..) |f, i| try collectTests(rt, m, .{ .ty = f.ty, .bits = Pool.slots(val.bits)[i] }, test_ty, fn_fi, seen, out, alloc);
        } else if (rt.types.isRef(d.inner)) {
            for (0..Pool.hdr(val.bits).length) |i| try collectTests(rt, m, .{ .ty = d.inner, .bits = Pool.slots(val.bits)[i] }, test_ty, fn_fi, seen, out, alloc);
        },
        else => {},
    }
}

pub fn runInFileTests(rt: *elu.Runtime, src: []const u8) !u64 {
    const info = try resolveDevTestType(rt);
    const m = try rt.spawn(src, .{});
    defer m.close();
    const res = try runMachine(m, DEFAULT_QUANTUM);
    if (res != .done) return error.TestFailed;
    var seen = std.AutoHashMap(u64, void).init(rt.gpa);
    defer seen.deinit();
    var cls: std.ArrayList(u64) = .empty;
    defer cls.deinit(rt.gpa);
    try collectTests(rt, m, res.done, info.test_ty, info.fn_fi, &seen, &cls, rt.gpa);
    for (cls.items) |cl| Pool.retain(cl);
    defer for (cls.items) |cl| m.activePool().release(&rt.types, cl);
    for (cls.items) |cl| {
        if (!Pool.isLive(cl)) return error.TestFailed;
        try m.resetAndPush(@ptrFromInt(Pool.slots(cl)[0]), cl, &.{});
        const tr = try runMachine(m, DEFAULT_QUANTUM);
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
        .text => if (depth > 0) try w.print("\"{s}\"", .{Pool.bytes(v.bits)}) else try w.writeAll(Pool.bytes(v.bits)),
        .handle => try w.print("<handle {d}>", .{v.bits}),
        .opt => if (v.bits == 0) try w.writeAll("nil") else try formatValue(rt, .{ .ty = d.inner, .bits = if (rt.types.isBoxedOpt(v.ty)) Pool.slots(v.bits)[0] else v.bits }, w, depth),
        .any => try formatValue(rt, .{ .ty = Pool.hdr(v.bits).length, .bits = Pool.slots(v.bits)[0] }, w, depth),
        .fn_type => try w.writeAll("<fn>"),
        .node => {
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
        const res = try runMachine(self.m, DEFAULT_QUANTUM);
        if (res != .done or (!is_type and !is_let)) {
            _ = printState(self.rt, self.m, w, res);
            return;
        }
        if (is_type) return self.type_defs.print(self.gpa, "\n{s}", .{trimmed});
        const val_bits = res.done.bits;
        const idx = for (self.fields.items, 0..) |fld, i| {
            if (std.mem.eql(u8, fld.name, bind_name)) break i;
        } else null;
        if (idx) |i| if (self.fields.items[i].ty == res.done.ty) {
            Pool.slots(self.env_ptr)[i] = val_bits;
            return;
        };
        const n = self.fields.items.len + @as(usize, if (idx == null) 1 else 0);
        if (idx == null) try self.fields.ensureUnusedCapacity(self.gpa, 1);
        const new_name: ?[]u8 = if (idx == null) try self.gpa.dupe(u8, bind_name) else null;
        errdefer if (new_name) |nm| self.gpa.free(nm);
        const tmp_fields = try self.gpa.alloc(ty.Field, n);
        defer self.gpa.free(tmp_fields);
        @memcpy(tmp_fields[0..self.fields.items.len], self.fields.items);
        if (idx) |i| tmp_fields[i].ty = res.done.ty else tmp_fields[n - 1] = .{ .name = new_name.?, .ty = res.done.ty };
        const nty = try self.rt.types.intern(.node, tmp_fields, ty.UNIT);
        const np = @intFromPtr(try self.m.allocObj(nty, @intCast(n), n * 8));
        if (self.env_ptr != 0) for (0..@min(n, Pool.hdr(self.env_ptr).length)) |i| {
            Pool.slots(np)[i] = Pool.slots(self.env_ptr)[i];
        };
        Pool.slots(np)[idx orelse (n - 1)] = val_bits;
        if (idx) |i| self.fields.items[i].ty = res.done.ty else self.fields.appendAssumeCapacity(.{ .name = new_name.?, .ty = res.done.ty });
        self.env_ptr = np;
        self.env_ty = nty;
    }
};

pub fn formatCompileErr(rt: *const elu.Runtime, src: []const u8, err: anyerror, w: *std.Io.Writer) void {
    const d = &rt.diag;
    const msg = d.msg();
    const orig = if (d.origin().len > 0) d.origin() else "<main>";
    if (msg.len > 0) w.print("error ({s}:{d}:{d}): {s} ({s})\n", .{ orig, d.line, d.col, msg, @errorName(err) }) catch {} else w.print("error ({s}:{d}:{d}): {s}\n", .{ orig, d.line, d.col, @errorName(err) }) catch {};
    const ln_opt: ?[]const u8 = if (d.srcLine().len > 0) d.srcLine() else blk: {
        var line_no: u32 = 1;
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |ln| : (line_no += 1) if (line_no == d.line) break :blk ln;
        break :blk null;
    };
    if (ln_opt) |ln| {
        w.print("  {d} | {s}\n", .{ d.line, ln }) catch {};
        var nbuf: [16]u8 = undefined;
        const pad = (if (std.fmt.bufPrint(&nbuf, "{d}", .{d.line})) |s| s.len else |_| 1) + 2;
        for (0..pad) |_| w.writeByte(' ') catch {};
        w.writeAll(" | ") catch {};
        const col = if (d.col > 1) @min(@as(usize, d.col - 1), ln.len) else 0;
        for (0..col) |_| w.writeByte(' ') catch {};
        const span = @max(@as(usize, 1), @min(@as(usize, d.span), @max(@as(usize, 1), ln.len -| col)));
        for (0..span) |_| w.writeByte('^') catch {};
        w.writeByte('\n') catch {};
    }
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
    var arg_i: usize = 1;
    var ext_paths: std.ArrayList([]const u8) = .empty;
    while (arg_i + 1 < args.len and std.mem.eql(u8, args[arg_i], "--ext")) : (arg_i += 2) {
        ext_paths.append(arena, args[arg_i + 1]) catch return 1;
    }
    var trimmed_args: std.ArrayList([]const u8) = .empty;
    trimmed_args.append(arena, args[0]) catch return 1;
    for (args[arg_i..]) |a| trimmed_args.append(arena, a) catch return 1;
    const eff_args = trimmed_args.items;
    var hc: HostCtx = .{ .io = io, .gpa = gpa, .argv = eff_args, .environ = init.environ };
    registerAll(&rt, &hc) catch return 1;
    if (init.environ.getPosix("ELU_EXT")) |env_ext| {
        var it = std.mem.splitScalar(u8, env_ext, ':');
        while (it.next()) |ep| if (ep.len > 0) loadExtension(&rt, ep) catch return 1;
    }
    for (ext_paths.items) |ep| loadExtension(&rt, ep) catch return 1;
    var wbuf: [512]u8 = undefined;
    var out_w: std.Io.File.Writer = .initStreaming(.stdout(), io, &wbuf);
    const w = &out_w.interface;
    defer w.flush() catch {};

    if (eff_args.len <= 1) {
        w.print("elu " ++ @import("elu_package").version ++ " (Zig {s})\nusage: elu [file.elu | expr | repl | test [file.elu]]\n", .{builtin.zig_version_string}) catch {};
        return 0;
    }
    if (std.mem.eql(u8, eff_args[1], "repl")) {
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
            sess.evalLine(line, w) catch |err| formatCompileErr(&rt, line, err, w);
            w.flush() catch {};
        }
        return 0;
    }
    if (std.mem.eql(u8, eff_args[1], "test")) {
        if (eff_args.len > 2) {
            const src = std.Io.Dir.cwd().readFileAlloc(io, eff_args[2], arena, .limited(MAX_SRC_BYTES)) catch {
                w.print("elu test: cannot read {s}\n", .{eff_args[2]}) catch {};
                return 1;
            };
            const n = runInFileTests(&rt, src) catch {
                w.writeAll("elu test: failed\n") catch {};
                return 1;
            };
            w.print("elu test {s}: ok ({d} in-file tests passed)\n", .{ eff_args[2], n }) catch {};
            return 0;
        }
        var total: u64 = 0;
        for (std_modules) |mod| {
            const msrc = stdSrc(arena, mod.src) catch return 1;
            total += runInFileTests(&rt, msrc) catch {
                w.print("elu test: failed in std/{s}\n", .{mod.name}) catch {};
                return 1;
            };
        }
        w.print("elu test: ok ({d} std modules, {d} in-file tests passed)\n", .{ std_modules.len, total }) catch {};
        return 0;
    }
    const src = std.Io.Dir.cwd().readFileAlloc(io, eff_args[1], arena, .limited(MAX_SRC_BYTES)) catch eff_args[1];
    const m = rt.spawn(src, .{}) catch |err| {
        formatCompileErr(&rt, src, err, w);
        return 1;
    };
    defer m.close();
    return if (printState(&rt, m, w, runMachine(m, DEFAULT_QUANTUM * 10) catch return 1)) 0 else 1;
}
