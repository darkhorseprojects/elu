const std = @import("std");
const builtin = @import("builtin");
const elu = @import("elu");
const ty = elu.ty;
const Arena = elu.heap.Arena;

const is_posix = builtin.os.tag != .windows;

pub const panic = if (builtin.mode == .small)
    std.debug.no_panic
else
    std.debug.FullPanic(std.debug.defaultPanic);

pub const StdModule = struct { name: []const u8, src: []const u8 };

fn minifyElu(comptime src: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(src.len * 10 + 1000);
        var buf: [src.len]u8 = undefined;
        var len: usize = 0;
        var i: usize = 0;
        var sp = false;
        while (i < src.len) {
            const c = src[i];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                sp = true;
                i += 1;
            } else if (c == '#') {
                sp = true;
                while (i < src.len and src[i] != '\n') i += 1;
            } else if (c == '[' or c == ']') {
                sp = false;
                buf[len] = c;
                len += 1;
                i += 1;
            } else {
                if (sp and len > 0 and buf[len - 1] != '[' and buf[len - 1] != ']') {
                    buf[len] = ' ';
                    len += 1;
                }
                sp = false;
                const start = i;
                if (c == '"') {
                    i += 1;
                    while (i < src.len) : (i += 1) {
                        if (src[i] == '\\' and i + 1 < src.len) {
                            i += 1;
                        } else if (src[i] == '"') {
                            i += 1;
                            break;
                        }
                    }
                } else if (c == '`') {
                    var nq: usize = 0;
                    while (i < src.len and src[i] == '`') : (nq += 1) i += 1;
                    var run: usize = 0;
                    while (i < src.len) : (i += 1) {
                        run = if (src[i] == '`') run + 1 else 0;
                        if (run == nq) {
                            i += 1;
                            break;
                        }
                    }
                } else i += 1;
                @memcpy(buf[len..][0 .. i - start], src[start..i]);
                len += i - start;
            }
        }
        const final = buf[0..len].*;
        return &final;
    }
}

pub const std_modules = blk: {
    const names = [_][]const u8{ "iter", "list", "map", "bytes", "text", "math", "crypto", "fs", "net", "http", "sys", "task", "pkg", "cli", "dev" };
    var out: [names.len]StdModule = undefined;
    for (names, 0..) |n, i| out[i] = .{ .name = n, .src = minifyElu(@embedFile("std_" ++ n)) };
    break :blk out;
};

const NetHandle = if (is_posix)
    struct { fd: std.posix.fd_t, is_server: bool }
else
    union(enum) { stream: std.Io.net.Stream, server: std.Io.net.Server };

pub const HostCtx = struct {
    io: if (is_posix) ?std.Io else std.Io = if (is_posix) null else undefined,
    gpa: std.mem.Allocator,
    argv: []const []const u8 = &.{},
    environ: std.process.Environ = .empty,
    rt: ?*elu.Runtime = null,
    handles: std.ArrayList(?NetHandle) = .empty,

    pub fn deinit(self: *HostCtx) void {
        for (self.handles.items) |*slot| if (slot.*) |*h| {
            os.netClose(self, h);
            slot.* = null;
        };
        self.handles.deinit(self.gpa);
    }
    fn allocHandle(self: *HostCtx, h: NetHandle) !u64 {
        try self.handles.append(self.gpa, h);
        return self.handles.items.len;
    }
    fn getHandle(self: *HostCtx, id: u64) !*NetHandle {
        if (id == 0 or id > self.handles.items.len) return error.InvalidHandle;
        return &(self.handles.items[@intCast(id - 1)] orelse return error.InvalidHandle);
    }
};

fn fmtU64(v: u64, buf: *[20]u8) []const u8 {
    var n = v;
    var i: usize = 20;
    while (true) {
        i -= 1;
        buf[i] = @intCast('0' + (n % 10));
        n /= 10;
        if (n == 0) break;
    }
    return buf[i..];
}

const os = if (is_posix) struct {
    fn toZ(s: []const u8, buf: *[4096]u8) ![*:0]const u8 {
        if (s.len >= buf.len or std.mem.indexOfScalar(u8, s, 0) != null) return error.NameTooLong;
        @memcpy(buf[0..s.len], s);
        buf[s.len] = 0;
        return @ptrCast(buf[0..s.len :0].ptr);
    }
    fn writeFd(fd: std.posix.fd_t, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) {
            const rc = std.posix.system.write(fd, data.ptr + off, data.len - off);
            switch (std.posix.errno(rc)) {
                .SUCCESS => off += @intCast(rc),
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
    }
    fn writeOut(_: *HostCtx, data: []const u8) void {
        writeFd(std.posix.STDOUT_FILENO, data) catch {};
    }
    fn readLine(_: *HostCtx, buf: *[4096]u8) []const u8 {
        var n: usize = 0;
        while (n < buf.len) {
            var ch: [1]u8 = undefined;
            if ((std.posix.read(std.posix.STDIN_FILENO, &ch) catch break) == 0 or ch[0] == '\n') break;
            buf[n] = ch[0];
            n += 1;
        }
        return std.mem.trimEnd(u8, buf[0..n], "\r");
    }
    fn readFile(_: *HostCtx, path: []const u8, alloc: std.mem.Allocator, max_bytes: usize) ![]u8 {
        const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0);
        defer _ = std.posix.system.close(fd);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var tmp: [8192]u8 = undefined;
        while (true) {
            const n = try std.posix.read(fd, &tmp);
            if (n == 0) break;
            if (out.items.len + n > max_bytes) return error.FileTooBig;
            try out.appendSlice(alloc, tmp[0..n]);
        }
        return out.toOwnedSlice(alloc);
    }
    fn writeFile(_: *HostCtx, path: []const u8, data: []const u8) bool {
        const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch return false;
        defer _ = std.posix.system.close(fd);
        return if (writeFd(fd, data)) true else |_| false;
    }
    fn statSize(_: *HostCtx, path: []const u8) ?i64 {
        var zbuf: [4096]u8 = undefined;
        const z = toZ(path, &zbuf) catch return null;
        if (builtin.os.tag == .linux) {
            var st: std.os.linux.Statx = undefined;
            return if (std.posix.errno(std.os.linux.statx(std.posix.AT.FDCWD, z, 0, .{ .SIZE = true }, &st)) == .SUCCESS) @intCast(st.size) else null;
        }
        var st: std.posix.Stat = undefined;
        return if (std.posix.errno(std.c.fstatat(std.posix.AT.FDCWD, z, &st, 0)) == .SUCCESS) @intCast(st.size) else null;
    }
    fn mkdirPath(_: *HostCtx, path: []const u8) bool {
        var buf: [4096]u8 = undefined;
        if (path.len == 0 or path.len >= buf.len or std.mem.indexOfScalar(u8, path, 0) != null) return false;
        @memcpy(buf[0..path.len], path);
        for (1..path.len) |i| if (buf[i] == '/') {
            buf[i] = 0;
            const e = std.posix.errno(std.posix.system.mkdir(@ptrCast(buf[0..i :0].ptr), 0o755));
            buf[i] = '/';
            if (e != .SUCCESS and e != .EXIST) return false;
        };
        buf[path.len] = 0;
        const e = std.posix.errno(std.posix.system.mkdir(@ptrCast(buf[0..path.len :0].ptr), 0o755));
        return e == .SUCCESS or e == .EXIST;
    }
    fn removeFile(_: *HostCtx, path: []const u8) bool {
        var b: [4096]u8 = undefined;
        return std.posix.errno(std.posix.system.unlink(toZ(path, &b) catch return false)) == .SUCCESS;
    }
    fn renameFile(_: *HostCtx, old: []const u8, new: []const u8) bool {
        var b0: [4096]u8 = undefined;
        var b1: [4096]u8 = undefined;
        return std.posix.errno(std.posix.system.rename(toZ(old, &b0) catch return false, toZ(new, &b1) catch return false)) == .SUCCESS;
    }
    fn randomBytes(_: *HostCtx, dst: []u8) !void {
        if (builtin.os.tag == .linux) {
            var off: usize = 0;
            while (off < dst.len) {
                const rc = std.os.linux.getrandom(dst.ptr + off, dst.len - off, 0);
                switch (std.posix.errno(rc)) {
                    .SUCCESS => off += @intCast(rc),
                    .INTR => continue,
                    else => return error.EntropyFailed,
                }
            }
        } else std.c.arc4random_buf(dst.ptr, dst.len);
    }
    fn getEnv(hc: *HostCtx, key: []const u8) []const u8 {
        return hc.environ.getPosix(key) orelse "";
    }
    fn clockNs(_: *HostCtx, comptime mono: bool) u64 {
        var ts: std.posix.timespec = undefined;
        _ = std.posix.system.clock_gettime(if (mono) std.posix.CLOCK.MONOTONIC else std.posix.CLOCK.REALTIME, &ts);
        return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
    }
    fn sleepNs(_: *HostCtx, ns: u64) void {
        const req: std.posix.timespec = .{ .sec = @intCast(ns / 1_000_000_000), .nsec = @intCast(ns % 1_000_000_000) };
        _ = std.posix.system.nanosleep(&req, null);
    }
    fn procRun(hc: *HostCtx, cmd: []const u8) i64 {
        var zbuf: [4096]u8 = undefined;
        const zcmd = toZ(cmd, &zbuf) catch return -1;
        const rc = std.posix.system.fork();
        if (std.posix.errno(rc) != .SUCCESS) return -1;
        const pid: std.posix.pid_t = @intCast(rc);
        if (pid == 0) {
            const argv_c = [_:null]?[*:0]const u8{ "/bin/sh", "-c", zcmd };
            const empty_env = [_:null]?[*:0]const u8{};
            const envp: [*:null]const ?[*:0]const u8 = if (hc.environ.block.view().slice.len > 0) @ptrCast(hc.environ.block.view().slice.ptr) else &empty_env;
            _ = std.posix.system.execve("/bin/sh", &argv_c, envp);
            std.posix.system.exit(127);
        }
        var status: i32 = 0;
        while (std.posix.errno(std.posix.system.waitpid(pid, &status, 0)) == .INTR) {}
        return if ((status & 0x7f) == 0) (status >> 8) & 0xff else -1;
    }
    fn parseIpv4(s: []const u8) !u32 {
        var octs: [4]u8 = undefined;
        var it = std.mem.splitScalar(u8, s, '.');
        for (&octs) |*o| o.* = std.fmt.parseInt(u8, it.next() orelse return error.InvalidAddress, 10) catch return error.InvalidAddress;
        if (it.next() != null) return error.InvalidAddress;
        return @bitCast(octs);
    }
    fn netOpen(_: *HostCtx, host: []const u8, port: u16, is_listen: bool) !NetHandle {
        const s_rc = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        if (std.posix.errno(s_rc) != .SUCCESS) return error.SocketFailed;
        const fd: std.posix.fd_t = @intCast(s_rc);
        errdefer _ = std.posix.system.close(fd);
        var sa: std.posix.sockaddr.in = .{ .family = std.posix.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = try parseIpv4(host) };
        if (is_listen) {
            const one: i32 = 1;
            _ = std.posix.system.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, @ptrCast(&one), @sizeOf(i32));
            if (std.posix.errno(std.posix.system.bind(fd, @ptrCast(&sa), @sizeOf(std.posix.sockaddr.in))) != .SUCCESS) return error.BindFailed;
            if (std.posix.errno(std.posix.system.listen(fd, 128)) != .SUCCESS) return error.ListenFailed;
        } else if (std.posix.errno(std.posix.system.connect(fd, @ptrCast(&sa), @sizeOf(std.posix.sockaddr.in))) != .SUCCESS) return error.ConnectFailed;
        return .{ .fd = fd, .is_server = is_listen };
    }
    fn netAccept(_: *HostCtx, nh: *NetHandle) !NetHandle {
        if (!nh.is_server) return error.InvalidHandle;
        const rc = std.posix.system.accept(nh.fd, null, null);
        return if (std.posix.errno(rc) == .SUCCESS) .{ .fd = @intCast(rc), .is_server = false } else error.AcceptFailed;
    }
    fn netRead(_: *HostCtx, nh: *NetHandle, buf: []u8) !usize {
        if (nh.is_server) return error.InvalidHandle;
        return std.posix.read(nh.fd, buf) catch 0;
    }
    fn netWrite(_: *HostCtx, nh: *NetHandle, data: []const u8) !i64 {
        if (nh.is_server) return error.InvalidHandle;
        writeFd(nh.fd, data) catch return -1;
        return @intCast(data.len);
    }
    fn netClose(_: *HostCtx, nh: *NetHandle) void {
        _ = std.posix.system.close(nh.fd);
    }
} else struct {
    fn writeOut(hc: *HostCtx, data: []const u8) void {
        var buf: [512]u8 = undefined;
        var w: std.Io.File.Writer = .init(.stdout(), hc.io, &buf);
        w.interface.writeAll(data) catch {};
        w.interface.flush() catch {};
    }
    fn readLine(hc: *HostCtx, buf: *[4096]u8) []const u8 {
        var r: std.Io.File.Reader = .init(.stdin(), hc.io, buf);
        return std.mem.trimEnd(u8, r.interface.takeDelimiterExclusive('\n') catch "", "\r");
    }
    fn readFile(hc: *HostCtx, path: []const u8, alloc: std.mem.Allocator, max_bytes: usize) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(hc.io, path, alloc, .limited(max_bytes));
    }
    fn writeFile(hc: *HostCtx, path: []const u8, data: []const u8) bool {
        return if (std.Io.Dir.cwd().writeFile(hc.io, .{ .sub_path = path, .data = data })) true else |_| false;
    }
    fn statSize(hc: *HostCtx, path: []const u8) ?i64 {
        return if (std.Io.Dir.cwd().statFile(hc.io, path, .{})) |st| @intCast(st.size) else |_| null;
    }
    fn mkdirPath(hc: *HostCtx, path: []const u8) bool {
        return if (std.Io.Dir.cwd().createDirPath(hc.io, path)) true else |_| false;
    }
    fn removeFile(hc: *HostCtx, path: []const u8) bool {
        return if (std.Io.Dir.cwd().deleteFile(hc.io, path)) true else |_| false;
    }
    fn renameFile(hc: *HostCtx, old: []const u8, new: []const u8) bool {
        return if (std.Io.Dir.rename(std.Io.Dir.cwd(), old, std.Io.Dir.cwd(), new, hc.io)) true else |_| false;
    }
    fn randomBytes(hc: *HostCtx, dst: []u8) !void {
        hc.io.random(dst);
    }
    fn getEnv(_: *HostCtx, _: []const u8) []const u8 {
        return "";
    }
    fn clockNs(hc: *HostCtx, comptime mono: bool) u64 {
        return @intCast((if (mono) std.Io.Clock.awake else std.Io.Clock.real).now(hc.io).nanoseconds);
    }
    fn sleepNs(hc: *HostCtx, ns: u64) void {
        hc.io.sleep(.fromNanoseconds(@intCast(ns)), .awake) catch {};
    }
    fn procRun(hc: *HostCtx, cmd: []const u8) i64 {
        var ch = std.process.spawn(hc.io, .{ .argv = &.{ "cmd", "/C", cmd } }) catch return -1;
        return switch (ch.wait(hc.io) catch return -1) {
            .exited => |c| c,
            else => -1,
        };
    }
    fn netOpen(hc: *HostCtx, host: []const u8, port: u16, is_listen: bool) !NetHandle {
        const addr = try std.Io.net.IpAddress.parse(host, port);
        return if (is_listen) .{ .server = try addr.listen(hc.io, .{ .reuse_address = true }) } else .{ .stream = try addr.connect(hc.io, .{ .mode = .stream }) };
    }
    fn netAccept(hc: *HostCtx, nh: *NetHandle) !NetHandle {
        return if (nh.* == .server) .{ .stream = try nh.server.accept(hc.io) } else error.InvalidHandle;
    }
    fn netRead(hc: *HostCtx, nh: *NetHandle, buf: []u8) !usize {
        if (nh.* != .stream) return error.InvalidHandle;
        var rbuf: [4096]u8 = undefined;
        var rdr = nh.stream.reader(hc.io, &rbuf);
        return rdr.interface.readSliceShort(buf) catch 0;
    }
    fn netWrite(hc: *HostCtx, nh: *NetHandle, data: []const u8) !i64 {
        if (nh.* != .stream) return error.InvalidHandle;
        var wbuf: [4096]u8 = undefined;
        var wr = nh.stream.writer(hc.io, &wbuf);
        wr.interface.writeAll(data) catch return -1;
        wr.interface.flush() catch return -1;
        return @intCast(data.len);
    }
    fn netClose(hc: *HostCtx, nh: *NetHandle) void {
        switch (nh.*) {
            .stream => |*s| s.close(hc.io),
            .server => |*s| s.deinit(hc.io),
        }
    }
};

const HostOp = enum {
    fs_read,
    fs_write,
    fs_exists,
    fs_mkdir,
    fs_remove,
    fs_rename,
    fs_stat,
    sha256,
    entropy,
    write,
    read_line,
    args,
    env,
    now,
    mono,
    sleep,
    proc,
    net_connect,
    net_listen,
    net_accept,
    net_read,
    net_write,
    net_close,
};

fn hOp(comptime k: HostOp) elu.HostFn {
    return struct {
        fn call(p: *anyopaque, m: *elu.Machine, a: []const elu.Value) !elu.Value {
            const hc: *HostCtx = @ptrCast(@alignCast(p));
            return switch (k) {
                .fs_read => blk: {
                    const data = try os.readFile(hc, try elu.Runtime.borrowBytes(m, a[0]), hc.gpa, 16 * 1024 * 1024);
                    defer hc.gpa.free(data);
                    break :blk .{ .ty = ty.TEXT, .bits = try m.allocBytes(ty.TEXT, data) };
                },
                .fs_stat => .{ .ty = ty.I64, .bits = @bitCast(os.statSize(hc, try elu.Runtime.borrowBytes(m, a[0])) orelse -1) },
                .fs_exists => .{ .ty = ty.BOOL, .bits = @intFromBool(os.statSize(hc, try elu.Runtime.borrowBytes(m, a[0])) != null) },
                .fs_write => .{ .ty = ty.BOOL, .bits = @intFromBool(os.writeFile(hc, try elu.Runtime.borrowBytes(m, a[0]), try elu.Runtime.borrowBytes(m, a[1]))) },
                .fs_mkdir => .{ .ty = ty.BOOL, .bits = @intFromBool(os.mkdirPath(hc, try elu.Runtime.borrowBytes(m, a[0]))) },
                .fs_remove => .{ .ty = ty.BOOL, .bits = @intFromBool(os.removeFile(hc, try elu.Runtime.borrowBytes(m, a[0]))) },
                .fs_rename => .{ .ty = ty.BOOL, .bits = @intFromBool(os.renameFile(hc, try elu.Runtime.borrowBytes(m, a[0]), try elu.Runtime.borrowBytes(m, a[1]))) },
                .sha256 => blk: {
                    var d: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(try elu.Runtime.borrowBytes(m, a[0]), &d, .{});
                    const digits = "0123456789abcdef";
                    var hex: [64]u8 = undefined;
                    for (d, 0..) |b, i| {
                        hex[i * 2] = digits[b >> 4];
                        hex[i * 2 + 1] = digits[b & 0xf];
                    }
                    break :blk .{ .ty = ty.TEXT, .bits = try m.allocBytes(ty.TEXT, &hex) };
                },
                .entropy => blk: {
                    if (a[0].bits > m.allowance.bytes or a[0].bits > std.math.maxInt(u32)) return error.MemoryExhausted;
                    const n: usize = @intCast(a[0].bits);
                    const nt = try m.rt.types.internNode(ty.U8);
                    const h = try m.allocObj(nt, @intCast(n), n);
                    try os.randomBytes(hc, Arena.payload(h)[0..n]);
                    break :blk .{ .ty = nt, .bits = @intFromPtr(h) };
                },
                .write => blk: {
                    os.writeOut(hc, try elu.Runtime.borrowBytes(m, a[0]));
                    break :blk .{ .ty = ty.UNIT };
                },
                .read_line => blk: {
                    var buf: [4096]u8 = undefined;
                    break :blk .{ .ty = ty.TEXT, .bits = try m.allocBytes(ty.TEXT, os.readLine(hc, &buf)) };
                },
                .args => blk: {
                    const nt = try m.rt.types.internNode(ty.TEXT);
                    const ptr = @intFromPtr(try m.allocObj(nt, @intCast(hc.argv.len), hc.argv.len * 8));
                    for (hc.argv, 0..) |arg, i| Arena.slots(ptr)[i] = try m.allocBytes(ty.TEXT, arg);
                    break :blk .{ .ty = nt, .bits = ptr };
                },
                .env => .{ .ty = ty.TEXT, .bits = try m.allocBytes(ty.TEXT, os.getEnv(hc, try elu.Runtime.borrowBytes(m, a[0]))) },
                .now => .{ .ty = ty.U64, .bits = os.clockNs(hc, false) },
                .mono => .{ .ty = ty.U64, .bits = os.clockNs(hc, true) },
                .sleep => blk: {
                    os.sleepNs(hc, a[0].bits);
                    break :blk .{ .ty = ty.UNIT };
                },
                .proc => .{ .ty = ty.I64, .bits = @bitCast(os.procRun(hc, try elu.Runtime.borrowBytes(m, a[0]))) },
                .net_connect, .net_listen => .{ .ty = ty.HANDLE, .bits = try hc.allocHandle(try os.netOpen(hc, try elu.Runtime.borrowBytes(m, a[0]), @truncate(a[1].bits), k == .net_listen)) },
                .net_accept => .{ .ty = ty.HANDLE, .bits = try hc.allocHandle(try os.netAccept(hc, try hc.getHandle(a[0].bits))) },
                .net_read => blk: {
                    const buf = try hc.gpa.alloc(u8, @min(@as(usize, @intCast(a[1].bits)), 65536));
                    defer hc.gpa.free(buf);
                    break :blk .{ .ty = ty.TEXT, .bits = try m.allocBytes(ty.TEXT, buf[0..try os.netRead(hc, try hc.getHandle(a[0].bits), buf)]) };
                },
                .net_write => .{ .ty = ty.I64, .bits = @bitCast(try os.netWrite(hc, try hc.getHandle(a[0].bits), try elu.Runtime.borrowBytes(m, a[1]))) },
                .net_close => blk: {
                    const id = a[0].bits;
                    os.netClose(hc, try hc.getHandle(id));
                    hc.handles.items[@intCast(id - 1)] = null;
                    break :blk .{ .ty = ty.UNIT };
                },
            };
        }
    }.call;
}

fn resolveSource(p: *anyopaque, space: []const u8, name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, space, "std")) {
        for (std_modules) |mod| if (std.mem.eql(u8, mod.name, name)) return mod.src;
        return null;
    }
    const hc: *HostCtx = @ptrCast(@alignCast(p));
    if (!std.mem.eql(u8, space, "file")) return null;
    return os.readFile(hc, name, if (hc.rt) |r| r.arena.allocator() else hc.gpa, 4 * 1024 * 1024) catch null;
}

pub fn registerAll(rt: *elu.Runtime, hc: *HostCtx) !void {
    const u8v = try rt.types.internNode(ty.U8);
    const txtv = try rt.types.internNode(ty.TEXT);
    const entries = .{
        .{ "fs/read", &[_]ty.TypeId{ty.TEXT}, ty.TEXT, HostOp.fs_read },
        .{ "fs/write", &[_]ty.TypeId{ ty.TEXT, ty.TEXT }, ty.BOOL, HostOp.fs_write },
        .{ "fs/exists", &[_]ty.TypeId{ty.TEXT}, ty.BOOL, HostOp.fs_exists },
        .{ "fs/mkdir", &[_]ty.TypeId{ty.TEXT}, ty.BOOL, HostOp.fs_mkdir },
        .{ "fs/remove", &[_]ty.TypeId{ty.TEXT}, ty.BOOL, HostOp.fs_remove },
        .{ "fs/rename", &[_]ty.TypeId{ ty.TEXT, ty.TEXT }, ty.BOOL, HostOp.fs_rename },
        .{ "fs/stat-size", &[_]ty.TypeId{ty.TEXT}, ty.I64, HostOp.fs_stat },
        .{ "crypto/sha256", &[_]ty.TypeId{ty.TEXT}, ty.TEXT, HostOp.sha256 },
        .{ "sys/entropy", &[_]ty.TypeId{ty.U64}, u8v, HostOp.entropy },
        .{ "sys/write", &[_]ty.TypeId{ty.TEXT}, ty.UNIT, HostOp.write },
        .{ "sys/read-line", &[_]ty.TypeId{}, ty.TEXT, HostOp.read_line },
        .{ "sys/args", &[_]ty.TypeId{}, txtv, HostOp.args },
        .{ "sys/env", &[_]ty.TypeId{ty.TEXT}, ty.TEXT, HostOp.env },
        .{ "sys/now", &[_]ty.TypeId{}, ty.U64, HostOp.now },
        .{ "sys/monotonic", &[_]ty.TypeId{}, ty.U64, HostOp.mono },
        .{ "sys/sleep", &[_]ty.TypeId{ty.U64}, ty.UNIT, HostOp.sleep },
        .{ "net/connect", &[_]ty.TypeId{ ty.TEXT, ty.U16 }, ty.HANDLE, HostOp.net_connect },
        .{ "net/listen", &[_]ty.TypeId{ ty.TEXT, ty.U16 }, ty.HANDLE, HostOp.net_listen },
        .{ "net/accept", &[_]ty.TypeId{ty.HANDLE}, ty.HANDLE, HostOp.net_accept },
        .{ "net/read", &[_]ty.TypeId{ ty.HANDLE, ty.U64 }, ty.TEXT, HostOp.net_read },
        .{ "net/write", &[_]ty.TypeId{ ty.HANDLE, ty.TEXT }, ty.I64, HostOp.net_write },
        .{ "net/close", &[_]ty.TypeId{ty.HANDLE}, ty.UNIT, HostOp.net_close },
        .{ "proc/run", &[_]ty.TypeId{ty.TEXT}, ty.I64, HostOp.proc },
    };
    inline for (entries) |e| {
        var fs: [4]ty.Field = undefined;
        for (e[1], 0..) |pt, i| fs[i] = .{ .ty = pt };
        _ = try rt.registerAuthority(e[0], try rt.types.intern(.fn_type, fs[0..e[1].len], e[2]), hOp(e[3]), @ptrCast(hc), false);
    }
    hc.rt = rt;
    rt.src_resolver = resolveSource;
    rt.src_ctx = @ptrCast(hc);
}

pub fn runInFileTests(rt: *elu.Runtime, src: []const u8) !u64 {
    const f = try rt.compile(src, null, &.{});
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const res = try m.advance(10_000_000, null);
    if (res != .done) return error.TestFailed;
    const fi = rt.types.fieldIndex(res.done.ty, "tests") orelse return 0;
    const th_ptr = Arena.slots(res.done.bits)[fi];
    const th = Arena.hdr(th_ptr);
    const td = rt.types.descs.items[th.ty];
    const n = if (td.fields.len > 0) td.fields.len else th.length;
    for (0..n) |i| {
        const eh_ptr = Arena.slots(th_ptr)[i];
        const cl_ptr = Arena.slots(eh_ptr)[rt.types.fieldIndex(Arena.hdr(eh_ptr).ty, "fn") orelse return error.TestFailed];
        m.state = .ready;
        try m.pushFrame(@ptrFromInt(Arena.slots(cl_ptr)[0]), cl_ptr, &.{}, elu.machine.NONE_SLOT);
        const tr = try m.advance(10_000_000, null);
        if (tr != .done or tr.done.bits == 0) return error.TestFailed;
    }
    return n;
}

fn writeParts(hc: *HostCtx, parts: []const []const u8) void {
    for (parts) |s| os.writeOut(hc, s);
}

pub fn main(init: std.process.Init.Minimal) void {
    var gpa_state: std.heap.DebugAllocator(.{ .safety = builtin.mode == .debug }) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = init.args.toSlice(arena) catch return;

    var threaded = if (!is_posix) std.Io.Threaded.init(gpa, .{}) else {};
    defer if (!is_posix) threaded.deinit();

    var rt = elu.Runtime.init(gpa) catch return;
    defer rt.deinit();
    var hc: HostCtx = if (is_posix)
        .{ .gpa = gpa, .argv = args, .environ = init.environ }
    else
        .{ .io = threaded.io(), .gpa = gpa, .argv = args, .environ = init.environ };
    defer hc.deinit();
    registerAll(&rt, &hc) catch return;

    var nb0: [20]u8 = undefined;
    var nb1: [20]u8 = undefined;
    if (args.len <= 1) return writeParts(&hc, &.{ "elu " ++ @import("elu_package").version ++ " (Zig ", builtin.zig_version_string, ")\nusage: elu [file.elu | expr | test [file.elu]]\n" });
    if (std.mem.eql(u8, args[1], "test")) {
        if (args.len > 2) {
            const src = os.readFile(&hc, args[2], arena, 4 * 1024 * 1024) catch return;
            const n = runInFileTests(&rt, src) catch return os.writeOut(&hc, "elu test: failed\n");
            return writeParts(&hc, &.{ "elu test ", args[2], ": ok (", fmtU64(n, &nb0), " in-file tests passed)\n" });
        }
        var total: u64 = 0;
        for (std_modules) |mod| total += runInFileTests(&rt, mod.src) catch return os.writeOut(&hc, "elu test: failed\n");
        return writeParts(&hc, &.{ "elu test: ok (", fmtU64(std_modules.len, &nb0), " std modules, ", fmtU64(total, &nb1), " in-file tests passed)\n" });
    }
    const src = os.readFile(&hc, args[1], arena, 4 * 1024 * 1024) catch args[1];
    const f = rt.compile(src, null, &.{}) catch |err|
        return writeParts(&hc, &.{ "compile err (", fmtU64(rt.err_line, &nb0), ":", fmtU64(rt.err_col, &nb1), "): ", @errorName(err), "\n" });
    const m = rt.create(f, &.{}, .{}) catch return;
    defer m.close();
    switch (m.advance(100_000_000, null) catch return) {
        .done => |v| writeParts(&hc, &.{ fmtU64(v.bits, &nb0), "\n" }),
        .failed => |fi| writeParts(&hc, &.{ "fail: ", fi.reason, "\n" }),
        else => os.writeOut(&hc, "yield\n"),
    }
}
