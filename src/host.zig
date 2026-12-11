const std = @import("std");
const builtin = @import("builtin");
const elu = @import("elu");
pub const c_api = @import("c_api");
pub const pkg = @import("pkg.zig");
const ty = elu.ty;
const Pool = elu.Pool;

pub const StdModule = struct { name: []const u8, src: []const u8 };
pub const DEFAULT_QUANTUM: u64 = 10_000_000;
pub const MAX_SRC_BYTES: usize = 4 * 1024 * 1024;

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
    rt: ?*elu.Runtime = null,
    argv: []const []const u8 = &.{},
    environ: std.process.Environ = .empty,
    fs_read_bit: elu.Grants = 0,
    loaded_exts: std.ArrayList([]u8) = .empty,
    stdin_mu: std.Io.Mutex = .init,
    stdin_buf: [4096]u8 = undefined,
    stdin_rdr: ?std.Io.File.Reader = null,

    pub fn getEnv(self: *const HostCtx, alloc: std.mem.Allocator, name: []const u8) !?[]u8 {
        if (builtin.os.tag != .windows) {
            return if (self.environ.getPosix(name)) |v| try alloc.dupe(u8, v) else null;
        }
        return self.environ.getAlloc(alloc, name) catch |e| switch (e) {
            error.EnvironmentVariableNotFound => null,
            else => return e,
        };
    }
    pub fn deinit(self: *HostCtx) void {
        for (self.loaded_exts.items) |p| self.gpa.free(p);
        self.loaded_exts.deinit(self.gpa);
    }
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

fn resolveIpAddr(io: std.Io, host_s: []const u8, port: u16) !std.Io.net.IpAddress {
    if (std.Io.net.IpAddress.parse(host_s, port)) |a| return a else |_| {}
    if (std.mem.eql(u8, host_s, "localhost")) return std.Io.net.IpAddress.parse("127.0.0.1", port);
    const hn = std.Io.net.HostName.init(host_s) catch return error.InvalidAddress;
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
                    break :blk .{ .ty = ty.BYTES, .bits = try m.allocBytes(ty.BYTES, data) };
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
                    break :blk .{ .ty = ty.BYTES, .bits = try m.allocBytes(ty.BYTES, &std.fmt.bytesToHex(d, .lower)) };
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
                    break :blk .{ .ty = ty.BYTES, .bits = try m.allocBytes(ty.BYTES, line) };
                },
                .args => blk: {
                    try m.chargeFuel(1 + hc.argv.len);
                    const nt = try m.rt.types.internNode(ty.BYTES);
                    const ptr = @intFromPtr(try m.allocObj(nt, @intCast(hc.argv.len), hc.argv.len * 8));
                    errdefer m.activePool().release(&m.rt.types, ptr);
                    for (hc.argv, 0..) |arg, i| Pool.slots(ptr)[i] = try m.allocBytes(ty.BYTES, arg);
                    break :blk .{ .ty = nt, .bits = ptr };
                },
                .env => blk: {
                    const v = try hc.getEnv(hc.gpa, try B(m, a[0]));
                    defer if (v) |s| hc.gpa.free(s);
                    break :blk .{ .ty = ty.BYTES, .bits = try m.allocBytes(ty.BYTES, v orelse "") };
                },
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
                    const rty = if (k == .net_read) ty.BYTES else try m.rt.types.internNode(ty.U8);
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

fn resolveSource(p: *anyopaque, caller_origin: []const u8, space: []const u8, name: []const u8, grants: elu.Grants, alloc: std.mem.Allocator) ?elu.SourceRes {
    if (std.mem.eql(u8, space, "std")) {
        for (std_modules) |mod| if (std.mem.eql(u8, mod.name, name)) {
            const src = stdSrc(alloc, mod.src) catch return null;
            const orig = std.fmt.allocPrint(alloc, "std/{s}", .{name}) catch return null;
            return .{ .src = src, .origin = orig };
        };
        return null;
    }
    const hc: *HostCtx = @ptrCast(@alignCast(p));
    if ((grants & hc.fs_read_bit) == 0) return null;
    if (std.mem.eql(u8, space, "pkg")) return if (grants == elu.ALL_GRANTS) pkg.resolvePkg(hc.rt orelse return null, hc, caller_origin, name, alloc) else null;
    if (!std.mem.eql(u8, space, "file")) return null;
    const cwd = std.Io.Dir.cwd();
    const base_dir: ?[]const u8 = if (caller_origin.len > 0 and caller_origin[0] != '<') std.fs.path.dirname(caller_origin) else null;
    if (base_dir) |bd| {
        if (pkg.joinPath(alloc, bd, name)) |rel| {
            if (cwd.readFileAlloc(hc.io, rel, alloc, .limited(MAX_SRC_BYTES))) |src| return .{ .src = src, .origin = rel } else |_| {}
        } else |_| {}
    }
    const src = cwd.readFileAlloc(hc.io, name, alloc, .limited(MAX_SRC_BYTES)) catch return null;
    return .{ .src = src, .origin = alloc.dupe(u8, name) catch return null };
}

pub fn registerAll(rt: *elu.Runtime, hc: *HostCtx) !void {
    hc.rt = rt;
    const u8v = try rt.types.internNode(ty.U8);
    const txtv = try rt.types.internNode(ty.BYTES);
    const entries = .{
        .{ "fs/read", &[_]ty.TypeId{ty.BYTES}, ty.BYTES, .fs_read },                       .{ "fs/write", &[_]ty.TypeId{ ty.BYTES, ty.BYTES }, ty.BOOL, .fs_write },
        .{ "fs/exists", &[_]ty.TypeId{ty.BYTES}, ty.BOOL, .fs_exists },                    .{ "fs/mkdir", &[_]ty.TypeId{ty.BYTES}, ty.BOOL, .fs_mkdir },
        .{ "fs/remove", &[_]ty.TypeId{ty.BYTES}, ty.BOOL, .fs_remove },                    .{ "fs/rename", &[_]ty.TypeId{ ty.BYTES, ty.BYTES }, ty.BOOL, .fs_rename },
        .{ "fs/stat-size", &[_]ty.TypeId{ty.BYTES}, ty.I64, .fs_stat },                    .{ "crypto/sha256", &[_]ty.TypeId{ty.BYTES}, ty.BYTES, .sha256 },
        .{ "sys/entropy", &[_]ty.TypeId{ty.U64}, u8v, .entropy },                          .{ "sys/write", &[_]ty.TypeId{ty.BYTES}, ty.UNIT, .write },
        .{ "sys/read-line", &[_]ty.TypeId{}, ty.BYTES, .read_line },                       .{ "sys/args", &[_]ty.TypeId{}, txtv, .args },
        .{ "sys/env", &[_]ty.TypeId{ty.BYTES}, ty.BYTES, .env },                           .{ "sys/now", &[_]ty.TypeId{}, ty.U64, .now },
        .{ "sys/monotonic", &[_]ty.TypeId{}, ty.U64, .mono },                              .{ "sys/sleep", &[_]ty.TypeId{ty.U64}, ty.UNIT, .sleep },
        .{ "net/connect", &[_]ty.TypeId{ ty.BYTES, ty.U16 }, ty.HANDLE, .net_connect },    .{ "net/listen", &[_]ty.TypeId{ ty.BYTES, ty.U16 }, ty.HANDLE, .net_listen },
        .{ "net/accept", &[_]ty.TypeId{ty.HANDLE}, ty.HANDLE, .net_accept },               .{ "net/read", &[_]ty.TypeId{ ty.HANDLE, ty.U64 }, ty.BYTES, .net_read },
        .{ "net/write", &[_]ty.TypeId{ ty.HANDLE, ty.BYTES }, ty.I64, .net_write },        .{ "net/read-bytes", &[_]ty.TypeId{ ty.HANDLE, ty.U64 }, u8v, .net_read_bytes },
        .{ "net/write-bytes", &[_]ty.TypeId{ ty.HANDLE, u8v }, ty.I64, .net_write_bytes }, .{ "net/close", &[_]ty.TypeId{ty.HANDLE}, ty.UNIT, .net_close },
        .{ "proc/run", &[_]ty.TypeId{ty.BYTES}, ty.I64, .proc },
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
