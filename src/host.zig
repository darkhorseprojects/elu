const std = @import("std");
const builtin = @import("builtin");
const elu = @import("elu");
const ty = elu.ty;
const Arena = elu.heap.Arena;

pub const panic = if (builtin.mode == .small) std.debug.no_panic else std.debug.FullPanic(std.debug.defaultPanic);
pub const StdModule = struct { name: []const u8, src: []const u8 };

pub const std_modules = blk: {
    const names = [_][]const u8{ "iter", "list", "map", "bytes", "text", "json", "math", "crypto", "fs", "net", "http", "sys", "task", "pkg", "cli", "dev" };
    var out: [names.len]StdModule = undefined;
    for (names, 0..) |n, i| out[i] = .{ .name = n, .src = @embedFile("std_" ++ n) };
    break :blk out;
};

const NetHandle = struct {
    hc: *HostCtx,
    kind: union(enum(u8)) {
        stream: struct { s: std.Io.net.Stream, rbuf: [4096]u8 = undefined, rdr: ?std.Io.net.Stream.Reader = null },
        server: std.Io.net.Server,
    },
    fn closeRaw(p: *anyopaque) void {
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
    rt: ?*elu.Runtime = null,
    fs_read_bit: u64 = 0,
    u8_vec_ty: ty.TypeId = 0,
    text_vec_ty: ty.TypeId = 0,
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
                    const data = try cwd.readFileAlloc(hc.io, try B(m, a[0]), hc.gpa, .limited(@min(16 * 1024 * 1024, m.availHeapBudget())));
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
                    const nt = if (hc.u8_vec_ty != 0) hc.u8_vec_ty else try m.rt.types.internNode(ty.U8);
                    const h = try m.allocObj(nt, @intCast(n), n);
                    hc.io.random(Arena.payload(h)[0..n]);
                    break :blk .{ .ty = nt, .bits = @intFromPtr(h) };
                },
                .write => blk: {
                    var buf: [512]u8 = undefined;
                    var w: std.Io.File.Writer = .init(.stdout(), hc.io, &buf);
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
                    const nt = if (hc.text_vec_ty != 0) hc.text_vec_ty else try m.rt.types.internNode(ty.TEXT);
                    var ptr = @intFromPtr(try m.allocObj(nt, @intCast(hc.argv.len), hc.argv.len * 8));
                    const mark = try m.pushRoot(&ptr, nt);
                    defer m.popRoots(mark);
                    for (hc.argv, 0..) |arg, i| Arena.slots(ptr)[i] = try m.allocBytes(ty.TEXT, arg);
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
                    const want = @min(@min(@as(usize, @intCast(a[1].bits)), 65536), @as(usize, @intCast(m.availHeapBudget())));
                    const buf = try hc.gpa.alloc(u8, want);
                    defer hc.gpa.free(buf);
                    const n = st.rdr.?.interface.readSliceShort(buf) catch return error.ReadFailed;
                    try m.chargeFuel(1 + n / 64);
                    const rty = if (k == .net_read) ty.TEXT else if (hc.u8_vec_ty != 0) hc.u8_vec_ty else try m.rt.types.internNode(ty.U8);
                    break :blk .{ .ty = rty, .bits = try m.allocBytes(rty, buf[0..n]) };
                },
                .net_write, .net_write_bytes => blk: {
                    const nh: *NetHandle = @ptrCast(@alignCast(try m.getHostHandle(a[0].bits, 0)));
                    const data = if (k == .net_write) try B(m, a[1]) else if (m.arena.isValidObj(a[1].bits)) Arena.bytes(a[1].bits) else return error.InvalidReference;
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

fn resolveSource(p: *anyopaque, space: []const u8, name: []const u8, grants: u64, alloc: std.mem.Allocator) ?[]const u8 {
    if (std.mem.eql(u8, space, "std")) {
        for (std_modules) |mod| if (std.mem.eql(u8, mod.name, name)) return mod.src;
        return null;
    }
    const hc: *HostCtx = @ptrCast(@alignCast(p));
    if (!std.mem.eql(u8, space, "file") or (grants & hc.fs_read_bit) == 0) return null;
    return std.Io.Dir.cwd().readFileAlloc(hc.io, name, alloc, .limited(4 * 1024 * 1024)) catch null;
}

pub fn registerAll(rt: *elu.Runtime, hc: *HostCtx) !void {
    const u8v = try rt.types.internNode(ty.U8);
    const txtv = try rt.types.internNode(ty.TEXT);
    hc.u8_vec_ty = u8v;
    hc.text_vec_ty = txtv;
    const entries = .{
        .{ "fs/read", &[_]ty.TypeId{ty.TEXT}, ty.TEXT, .fs_read, false },                        .{ "fs/write", &[_]ty.TypeId{ ty.TEXT, ty.TEXT }, ty.BOOL, .fs_write, false },
        .{ "fs/exists", &[_]ty.TypeId{ty.TEXT}, ty.BOOL, .fs_exists, false },                    .{ "fs/mkdir", &[_]ty.TypeId{ty.TEXT}, ty.BOOL, .fs_mkdir, false },
        .{ "fs/remove", &[_]ty.TypeId{ty.TEXT}, ty.BOOL, .fs_remove, false },                    .{ "fs/rename", &[_]ty.TypeId{ ty.TEXT, ty.TEXT }, ty.BOOL, .fs_rename, false },
        .{ "fs/stat-size", &[_]ty.TypeId{ty.TEXT}, ty.I64, .fs_stat, false },                    .{ "crypto/sha256", &[_]ty.TypeId{ty.TEXT}, ty.TEXT, .sha256, false },
        .{ "sys/entropy", &[_]ty.TypeId{ty.U64}, u8v, .entropy, false },                         .{ "sys/write", &[_]ty.TypeId{ty.TEXT}, ty.UNIT, .write, false },
        .{ "sys/read-line", &[_]ty.TypeId{}, ty.TEXT, .read_line, true },                        .{ "sys/args", &[_]ty.TypeId{}, txtv, .args, false },
        .{ "sys/env", &[_]ty.TypeId{ty.TEXT}, ty.TEXT, .env, false },                            .{ "sys/now", &[_]ty.TypeId{}, ty.U64, .now, false },
        .{ "sys/monotonic", &[_]ty.TypeId{}, ty.U64, .mono, false },                             .{ "sys/sleep", &[_]ty.TypeId{ty.U64}, ty.UNIT, .sleep, true },
        .{ "net/connect", &[_]ty.TypeId{ ty.TEXT, ty.U16 }, ty.HANDLE, .net_connect, true },     .{ "net/listen", &[_]ty.TypeId{ ty.TEXT, ty.U16 }, ty.HANDLE, .net_listen, false },
        .{ "net/accept", &[_]ty.TypeId{ty.HANDLE}, ty.HANDLE, .net_accept, true },               .{ "net/read", &[_]ty.TypeId{ ty.HANDLE, ty.U64 }, ty.TEXT, .net_read, true },
        .{ "net/write", &[_]ty.TypeId{ ty.HANDLE, ty.TEXT }, ty.I64, .net_write, true },         .{ "net/read-bytes", &[_]ty.TypeId{ ty.HANDLE, ty.U64 }, u8v, .net_read_bytes, true },
        .{ "net/write-bytes", &[_]ty.TypeId{ ty.HANDLE, u8v }, ty.I64, .net_write_bytes, true }, .{ "net/close", &[_]ty.TypeId{ty.HANDLE}, ty.UNIT, .net_close, false },
        .{ "proc/run", &[_]ty.TypeId{ty.TEXT}, ty.I64, .proc, true },
    };
    inline for (entries) |e| {
        var fs: [4]ty.Field = undefined;
        for (e[1], 0..) |pt, i| fs[i] = .{ .ty = pt };
        const id = try rt.registerAuthority(e[0], try rt.types.intern(.fn_type, fs[0..e[1].len], e[2]), hOp(e[3]), @ptrCast(hc), e[4]);
        if (e[3] == .fs_read) hc.fs_read_bit = @as(u64, 1) << @intCast(id);
    }
    hc.rt = rt;
    rt.src_resolver = resolveSource;
    rt.src_ctx = @ptrCast(hc);
}

fn runYield(m: *elu.Machine, req: elu.machine.YieldInfo, out: *?elu.Value) void {
    const he = m.rt.hosts.items[req.host_id];
    out.* = he.func(he.ctx, m, req.args) catch |e| {
        _ = m.fail(@errorName(e));
        return;
    };
}

pub fn runMachine(m: *elu.Machine, quantum: u64) !elu.State {
    var reply: ?elu.Value = null;
    while (true) {
        const res = try m.advance(quantum, reply);
        reply = null;
        switch (res) {
            .ready => continue,
            .yield => |req| {
                runYield(m, req, &reply);
                if (reply == null) return m.state;
            },
            else => return res,
        }
    }
}

const YieldDone = struct { idx: usize, reply: ?elu.Value };

fn runYieldPush(io: std.Io, m: *elu.Machine, req: elu.machine.YieldInfo, idx: usize, q: *std.Io.Queue(YieldDone)) void {
    var reply: ?elu.Value = null;
    runYield(m, req, &reply);
    q.putOneUncancelable(io, .{ .idx = idx, .reply = reply }) catch {};
}

pub fn runAll(io: std.Io, alloc: std.mem.Allocator, machines: []*elu.Machine, quantum: u64) !void {
    if (machines.len == 0) return;
    const replies = try alloc.alloc(?elu.Value, machines.len);
    defer alloc.free(replies);
    @memset(replies, null);
    const in_flight = try alloc.alloc(bool, machines.len);
    defer alloc.free(in_flight);
    @memset(in_flight, false);
    const qbuf = try alloc.alloc(YieldDone, machines.len);
    defer alloc.free(qbuf);
    const done_buf = try alloc.alloc(YieldDone, machines.len);
    defer alloc.free(done_buf);

    var q: std.Io.Queue(YieldDone) = .init(qbuf);
    var group: std.Io.Group = .init;
    defer {
        q.close(io);
        group.cancel(io);
    }
    var pending: usize = 0;

    while (true) {
        var ready: usize = 0;
        for (machines, 0..) |m, i| {
            if (m.state == .ready or (m.state == .yield and !in_flight[i] and replies[i] != null)) {
                const rep = replies[i];
                replies[i] = null;
                _ = try m.advance(quantum, rep);
            }
            switch (m.state) {
                .ready => ready += 1,
                .yield => if (!in_flight[i]) {
                    in_flight[i] = true;
                    pending += 1;
                    group.async(io, runYieldPush, .{ io, m, m.state.yield, i, &q });
                },
                .done, .failed => {},
            }
        }
        if (ready == 0 and pending == 0) return;
        if (pending > 0) {
            const n = try q.get(io, done_buf, if (ready == 0) 1 else 0);
            for (done_buf[0..n]) |d| {
                in_flight[d.idx] = false;
                pending -= 1;
                replies[d.idx] = d.reply;
            }
        }
    }
}

pub fn runInFileTests(rt: *elu.Runtime, src: []const u8) !u64 {
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const res = try runMachine(m, 10_000_000);
    if (res != .done) return error.TestFailed;
    const mod_d = rt.types.descs.items[res.done.ty];
    if (mod_d.kind != .node or mod_d.fields.len == 0 or !m.arena.isValidObj(res.done.bits)) return 0;
    const fi = rt.types.fieldIndex(res.done.ty, "tests") orelse return 0;
    var mod_ptr = res.done.bits;
    const rm = try m.pushRoot(&mod_ptr, res.done.ty);
    defer m.popRoots(rm);
    const td = rt.types.descs.items[mod_d.fields[fi].ty];
    if (td.kind != .node) return error.TestFailed;
    const fn_bool = try rt.types.intern(.fn_type, &.{}, ty.BOOL);
    const n = if (td.fields.len > 0) td.fields.len else Arena.hdr(Arena.slots(mod_ptr)[fi]).length;
    for (0..n) |i| {
        const th_ptr = Arena.slots(mod_ptr)[fi];
        const eh_ty = if (td.fields.len > 0) td.fields[i].ty else td.inner;
        if (!m.arena.isValidObj(th_ptr) or rt.types.descs.items[eh_ty].kind != .node) return error.TestFailed;
        const eh_ptr = Arena.slots(th_ptr)[i];
        const ffi = rt.types.fieldIndex(eh_ty, "fn") orelse return error.TestFailed;
        if (!m.arena.isValidObj(eh_ptr) or rt.types.descs.items[eh_ty].fields[ffi].ty != fn_bool) return error.TestFailed;
        const cl_ptr = Arena.slots(eh_ptr)[ffi];
        if (!m.arena.isValidObj(cl_ptr)) return error.TestFailed;
        try m.resetAndPush(@ptrFromInt(Arena.slots(cl_ptr)[0]), cl_ptr, &.{});
        const tr = try runMachine(m, 10_000_000);
        if (tr != .done or tr.done.ty != ty.BOOL or tr.done.bits == 0) return error.TestFailed;
    }
    return n;
}

fn formatValue(rt: *elu.Runtime, v: elu.Value, w: *std.Io.Writer, depth: usize) !void {
    if (depth > 8) return w.writeAll("...");
    const d = rt.types.descs.items[v.ty];
    switch (d.kind) {
        .unit, .never => try w.writeAll("nil"),
        .bool => try w.writeAll(if (v.bits != 0) "true" else "false"),
        .int => if (d.signed) try w.print("{d}", .{@as(i64, @bitCast(v.bits))}) else try w.print("{d}", .{v.bits}),
        .float => try w.print("{d}", .{if (d.bits == 32) @as(f64, @as(f32, @bitCast(@as(u32, @truncate(v.bits))))) else @as(f64, @bitCast(v.bits))}),
        .symbol => if (v.bits < rt.symbols.items.len) try w.print(":{s}", .{rt.symbols.items[@intCast(v.bits)]}) else try w.print(":{d}", .{v.bits}),
        .text => if (depth > 0) try w.print("\"{s}\"", .{Arena.bytes(v.bits)}) else try w.writeAll(Arena.bytes(v.bits)),
        .handle => try w.print("<handle {d}>", .{v.bits}),
        .opt => if (v.bits == 0) try w.writeAll("nil") else try formatValue(rt, .{ .ty = d.inner, .bits = if (rt.types.isBoxedOpt(v.ty)) Arena.slots(v.bits)[0] else v.bits }, w, depth),
        .any => try formatValue(rt, .{ .ty = Arena.hdr(v.bits).length, .bits = Arena.slots(v.bits)[0] }, w, depth),
        .fn_type => try w.writeAll("<fn>"),
        .node => {
            try w.writeByte('[');
            const h = Arena.hdr(v.bits);
            if (d.fields.len > 0) {
                for (d.fields, 0..) |f, i| {
                    if (i > 0) try w.writeByte(' ');
                    if (f.name.len > 0) try w.print(":{s} ", .{f.name});
                    try formatValue(rt, .{ .ty = f.ty, .bits = Arena.slots(v.bits)[i] }, w, depth + 1);
                }
            } else {
                const n = @min(@as(usize, h.length), 16);
                for (0..n) |i| {
                    if (i > 0) try w.writeByte(' ');
                    try formatValue(rt, .{ .ty = d.inner, .bits = elu.ops.readPacked(&rt.types, d.inner, Arena.payload(h), i) }, w, depth + 1);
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
        return .{ .rt = rt, .gpa = gpa, .m = try elu.Machine.initEmpty(rt, .{}, std.math.maxInt(u64)) };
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
        const f = try elu.compile_mod.compileWithGrants(self.rt, self.gpa, prog.items, null, &.{}, std.math.maxInt(u64), if (self.env_ptr != 0) .{ .live = self.env_ty } else .none, null, std.math.maxInt(usize));
        defer f.unit.release();
        const rm = if (self.env_ptr != 0) try self.m.pushRoot(&self.env_ptr, self.env_ty) else self.m.temp_roots.items.len;
        defer self.m.popRoots(rm);
        try self.m.resetAndPush(f, 0, if (self.env_ptr != 0) &.{.{ .ty = self.env_ty, .bits = self.env_ptr }} else &.{});
        const res = try runMachine(self.m, 10_000_000);
        if (res != .done or (!is_type and !is_let)) {
            _ = printState(self.rt, self.m, w, res);
            return;
        }
        if (is_type) return self.type_defs.print(self.gpa, "\n{s}", .{trimmed});
        var val_bits = res.done.bits;
        const vrm = try self.m.pushRoot(&val_bits, res.done.ty);
        defer self.m.popRoots(vrm);
        const idx = for (self.fields.items, 0..) |fld, i| {
            if (std.mem.eql(u8, fld.name, bind_name)) break i;
        } else null;
        if (idx) |i| if (self.fields.items[i].ty == res.done.ty) {
            Arena.slots(self.env_ptr)[i] = val_bits;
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
        if (self.env_ptr != 0) for (0..@min(n, Arena.hdr(self.env_ptr).length)) |i| {
            Arena.slots(np)[i] = Arena.slots(self.env_ptr)[i];
        };
        Arena.slots(np)[idx orelse (n - 1)] = val_bits;
        if (idx) |i| self.fields.items[i].ty = res.done.ty else self.fields.appendAssumeCapacity(.{ .name = new_name.?, .ty = res.done.ty });
        self.env_ptr = np;
        self.env_ty = nty;
    }
};

pub fn formatCompileErr(rt: *const elu.Runtime, src: []const u8, err: anyerror, w: *std.Io.Writer) void {
    const msg = rt.errMsg();
    const orig = if (rt.errOrigin().len > 0) rt.errOrigin() else "<main>";
    if (msg.len > 0) w.print("error ({s}:{d}:{d}): {s} ({s})\n", .{ orig, rt.err_line, rt.err_col, msg, @errorName(err) }) catch {} else w.print("error ({s}:{d}:{d}): {s}\n", .{ orig, rt.err_line, rt.err_col, @errorName(err) }) catch {};
    const ln_opt: ?[]const u8 = if (rt.errSrcLine().len > 0) rt.errSrcLine() else blk: {
        var line_no: u32 = 1;
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |ln| : (line_no += 1) if (line_no == rt.err_line) break :blk ln;
        break :blk null;
    };
    if (ln_opt) |ln| {
        w.print("  {d} | {s}\n", .{ rt.err_line, ln }) catch {};
        var nbuf: [16]u8 = undefined;
        const pad = (if (std.fmt.bufPrint(&nbuf, "{d}", .{rt.err_line})) |s| s.len else |_| 1) + 2;
        for (0..pad) |_| w.writeByte(' ') catch {};
        w.writeAll(" | ") catch {};
        const col = if (rt.err_col > 1) @min(@as(usize, rt.err_col - 1), ln.len) else 0;
        for (0..col) |_| w.writeByte(' ') catch {};
        const span = @max(@as(usize, 1), @min(@as(usize, rt.err_span), @max(@as(usize, 1), ln.len -| col)));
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
    var hc: HostCtx = .{ .io = io, .gpa = gpa, .argv = args, .environ = init.environ };
    registerAll(&rt, &hc) catch return 1;
    var wbuf: [512]u8 = undefined;
    var out_w: std.Io.File.Writer = .init(.stdout(), io, &wbuf);
    const w = &out_w.interface;
    defer w.flush() catch {};

    if (args.len <= 1) {
        w.print("elu " ++ @import("elu_package").version ++ " (Zig {s})\nusage: elu [file.elu | expr | repl | test [file.elu]]\n", .{builtin.zig_version_string}) catch {};
        return 0;
    }
    if (std.mem.eql(u8, args[1], "repl")) {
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
    if (std.mem.eql(u8, args[1], "test")) {
        if (args.len > 2) {
            const src = std.Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(4 * 1024 * 1024)) catch {
                w.print("elu test: cannot read {s}\n", .{args[2]}) catch {};
                return 1;
            };
            const n = runInFileTests(&rt, src) catch {
                w.writeAll("elu test: failed\n") catch {};
                return 1;
            };
            w.print("elu test {s}: ok ({d} in-file tests passed)\n", .{ args[2], n }) catch {};
            return 0;
        }
        var total: u64 = 0;
        for (std_modules) |mod| total += runInFileTests(&rt, mod.src) catch {
            w.print("elu test: failed in std/{s}\n", .{mod.name}) catch {};
            return 1;
        };
        w.print("elu test: ok ({d} std modules, {d} in-file tests passed)\n", .{ std_modules.len, total }) catch {};
        return 0;
    }
    const src = std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(4 * 1024 * 1024)) catch args[1];
    const f = rt.compile(src, null, &.{}) catch |err| {
        formatCompileErr(&rt, src, err, w);
        return 1;
    };
    defer f.unit.release();
    const m = rt.create(f, &.{}, .{}) catch return 1;
    defer m.close();
    return if (printState(&rt, m, w, runMachine(m, 100_000_000) catch return 1)) 0 else 1;
}
