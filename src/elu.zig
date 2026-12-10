const std = @import("std");
pub const ty = @import("type.zig");
pub const mem = @import("mem.zig");
pub const emit = @import("emit.zig");
pub const parse = @import("parse.zig");
pub const compile_mod = @import("compile.zig");
pub const graph = @import("graph.zig");
pub const machine = @import("machine.zig");
pub const ops = @import("ops.zig");

pub const TypeId = ty.TypeId;
pub const Pool = mem.Pool;
pub const Fn = emit.Fn;
pub const CodeUnit = emit.CodeUnit;
pub const HOST_BIT = mem.HOST_BIT;
pub const Grants = u64;
pub const ALL_GRANTS: Grants = std.math.maxInt(u64);
pub const MAX_HANDLES: usize = 4096;
pub const NONE_SLOT: u32 = std.math.maxInt(u32);

pub const Machine = machine.Machine;
pub const Frame = machine.Frame;
pub const State = machine.State;
pub const RunSlice = machine.RunSlice;
pub const HostResource = machine.HostResource;
pub const Allowance = machine.Allowance;
pub const SpawnOpts = machine.SpawnOpts;
pub const OpTag = ops.OpTag;
pub const ParGroupSpec = ops.ParGroupSpec;
pub const rtOp = ops.rtOp;
pub const packOp = ops.packOp;
pub const packInt = ops.packInt;
pub const readPacked = ops.readPacked;

pub fn hasGrant(g: Grants, id: usize) bool {
    return id < 64 and (g & (@as(u64, 1) << @intCast(id))) != 0;
}
pub fn hostId(bits: u64) ?usize {
    return if ((bits & HOST_BIT) != 0) @intCast(bits & ~HOST_BIT) else null;
}

pub const Diag = struct {
    line: u32 = 1,
    col: u32 = 1,
    span: u16 = 1,
    orig_buf: [128]u8 = undefined,
    orig_len: usize = 0,
    line_buf: [256]u8 = undefined,
    line_len: usize = 0,
    msg_buf: [256]u8 = undefined,
    msg_len: usize = 0,
    pub fn msg(self: *const Diag) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }
    pub fn origin(self: *const Diag) []const u8 {
        return self.orig_buf[0..self.orig_len];
    }
    pub fn srcLine(self: *const Diag) []const u8 {
        return self.line_buf[0..self.line_len];
    }
    pub fn setLoc(self: *Diag, orig: []const u8, line: u32, col: u32, span: u16, sl: []const u8) void {
        self.line = line;
        self.col = col;
        self.span = span;
        self.orig_len = @min(orig.len, self.orig_buf.len);
        @memcpy(self.orig_buf[0..self.orig_len], orig[0..self.orig_len]);
        self.line_len = @min(sl.len, self.line_buf.len);
        @memcpy(self.line_buf[0..self.line_len], sl[0..self.line_len]);
    }
    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        self.msg_len = if (std.fmt.bufPrint(&self.msg_buf, fmt, args)) |b| b.len else |_| 0;
    }
    pub fn setType(self: *Diag, types: *const ty.Table, exp: TypeId, got: TypeId) void {
        var b1: [128]u8 = undefined;
        var b2: [128]u8 = undefined;
        var w1 = std.Io.Writer.fixed(&b1);
        var w2 = std.Io.Writer.fixed(&b2);
        types.formatType(exp, &w1) catch {};
        types.formatType(got, &w2) catch {};
        self.set("expected {s}, got {s}", .{ w1.buffered(), w2.buffered() });
    }
    pub fn format(self: *const Diag, src: []const u8, w: *std.Io.Writer, err_name: []const u8) !void {
        const orig = if (self.orig_len > 0) self.origin() else "<main>";
        if (self.msg_len > 0) try w.print("error ({s}:{d}:{d}): {s} ({s})\n", .{ orig, self.line, self.col, self.msg(), err_name }) else try w.print("error ({s}:{d}:{d}): {s}\n", .{ orig, self.line, self.col, err_name });
        const ln_opt: ?[]const u8 = if (self.line_len > 0) self.srcLine() else blk: {
            var line_no: u32 = 1;
            var it = std.mem.splitScalar(u8, src, '\n');
            while (it.next()) |ln| : (line_no += 1) if (line_no == self.line) break :blk ln;
            break :blk null;
        };
        if (ln_opt) |ln| {
            try w.print("  {d} | {s}\n", .{ self.line, ln });
            var nbuf: [16]u8 = undefined;
            const pad = (if (std.fmt.bufPrint(&nbuf, "{d}", .{self.line})) |s| s.len else |_| 1) + 2;
            for (0..pad) |_| try w.writeByte(' ');
            try w.writeAll(" | ");
            const col = if (self.col > 1) @min(@as(usize, self.col - 1), ln.len) else 0;
            for (0..col) |_| try w.writeByte(' ');
            const sp = @max(@as(usize, 1), @min(@as(usize, self.span), @max(@as(usize, 1), ln.len -| col)));
            for (0..sp) |_| try w.writeByte('^');
            try w.writeByte('\n');
        }
    }
};

pub const MetaMark = struct { types: usize, syms: usize, gen: u64 };
pub const Value = extern struct { ty: TypeId, bits: u64 = 0 };
pub const HostFn = *const fn (*anyopaque, *Machine, []const Value) anyerror!Value;
pub const HostEntry = struct { name: []const u8, sig: TypeId, func: HostFn, ctx: *anyopaque };
pub const Cleanup = struct { ptr: *anyopaque, free_fn: *const fn (*anyopaque) void };
pub const SourceRes = struct { src: []const u8, origin: []const u8 };
pub const SourceResolver = *const fn (*anyopaque, []const u8, []const u8, []const u8, Grants, std.mem.Allocator) ?SourceRes;
pub const CompileOpts = compile_mod.CompileOpts;

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    types: ty.Table,
    syms: std.ArrayList([:0]const u8) = .empty,
    sym_map: std.StringHashMapUnmanaged(u32) = .empty,
    hosts: std.ArrayList(HostEntry) = .empty,
    cleanups: std.ArrayList(Cleanup) = .empty,
    src_resolver: ?SourceResolver = null,
    src_ctx: ?*anyopaque = null,
    diag: Diag = .{},
    code_bytes: std.atomic.Value(usize) = .init(0),
    active_workers: std.atomic.Value(u32) = .init(0),
    max_workers: u32 = 8,
    meta_gen: std.atomic.Value(u64) = .init(0),

    pub fn init(gpa: std.mem.Allocator) !Runtime {
        return .{ .gpa = gpa, .types = try ty.Table.init(gpa) };
    }
    pub fn deinit(self: *Runtime) void {
        for (self.cleanups.items) |c| c.free_fn(c.ptr);
        self.cleanups.deinit(self.gpa);
        for (self.syms.items) |s| self.gpa.free(s);
        self.syms.deinit(self.gpa);
        self.sym_map.deinit(self.gpa);
        self.hosts.deinit(self.gpa);
        self.types.deinit();
    }
    pub fn lockMeta(self: *Runtime) void {
        self.types.lock();
    }
    pub fn unlockMeta(self: *Runtime) void {
        self.types.unlock();
    }
    pub fn mark(self: *Runtime) MetaMark {
        self.lockMeta();
        defer self.unlockMeta();
        return .{ .types = self.types.count(), .syms = self.syms.items.len, .gen = self.meta_gen.load(.acquire) };
    }
    pub fn rollbackLocked(self: *Runtime, mk: MetaMark) void {
        self.lockMeta();
        defer self.unlockMeta();
        if (self.meta_gen.load(.acquire) != mk.gen) return;
        self.types.rollback(mk.types);
        while (self.syms.items.len > mk.syms) {
            const s = self.syms.pop().?;
            _ = self.sym_map.remove(s);
            self.gpa.free(s);
        }
    }
    pub fn internSymbol(self: *Runtime, name: []const u8) !u32 {
        self.lockMeta();
        defer self.unlockMeta();
        if (self.sym_map.get(name)) |id| return id;
        if (self.syms.items.len >= 65536) return error.OutOfMemory;
        const dup = try self.gpa.dupeSentinel(u8, name, 0);
        errdefer self.gpa.free(dup);
        const id: u32 = @intCast(self.syms.items.len);
        try self.syms.append(self.gpa, dup);
        try self.sym_map.put(self.gpa, dup, id);
        return id;
    }
    pub fn sym(self: *const Runtime, id: u32) [:0]const u8 {
        return self.syms.items[id];
    }
    pub fn symCount(self: *const Runtime) usize {
        return self.syms.items.len;
    }
    pub fn registerAuthority(self: *Runtime, name: []const u8, sig: TypeId, func: HostFn, ctx: *anyopaque) !u32 {
        self.lockMeta();
        defer self.unlockMeta();
        for (self.hosts.items, 0..) |h, i| if (std.mem.eql(u8, h.name, name)) return @intCast(i);
        if (self.hosts.items.len >= 64) return error.OutOfMemory;
        const id: u32 = @intCast(self.hosts.items.len);
        try self.hosts.append(self.gpa, .{ .name = name, .sig = sig, .func = func, .ctx = ctx });
        return id;
    }
    pub fn setSourceResolver(self: *Runtime, r: SourceResolver, ctx: *anyopaque) void {
        self.src_resolver = r;
        self.src_ctx = ctx;
    }
    pub fn spawn(self: *Runtime, src: []const u8, opts: SpawnOpts) !*Machine {
        return Machine.open(self, src, opts);
    }
    pub fn restore(self: *Runtime, bytes: []const u8, allowance: Allowance) !*Machine {
        return graph.restoreMachine(self, bytes, allowance);
    }
    pub fn borrowBytes(m: *const Machine, val: Value) ![]const u8 {
        const d = m.rt.types.get(val.ty);
        if (d.kind != .text and !(m.rt.types.isVec(val.ty) and d.inner == ty.U8)) return error.TypeMismatch;
        return if (Pool.isLive(val.bits) and Pool.hdr(val.bits).ty == val.ty) Pool.bytes(val.bits) else error.InvalidReference;
    }
};
