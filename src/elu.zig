const std = @import("std");
pub const ty = @import("type.zig");
pub const emit = @import("emit.zig");
pub const compile_mod = @import("compile.zig");
pub const ops = @import("ops.zig");
pub const heap = @import("heap.zig");
pub const machine = @import("machine.zig");
pub const graph = @import("graph.zig");

pub const TypeId = ty.TypeId;
pub const Value = machine.Value;
pub const Allowance = machine.Allowance;
pub const State = machine.State;
pub const Machine = machine.Machine;
pub const Fn = emit.Fn;
pub const Binding = compile_mod.Binding;
pub const HostFn = machine.HostFn;
pub const SourceResolver = *const fn (ctx: *anyopaque, space: []const u8, name: []const u8, grants: u64, alloc: std.mem.Allocator) ?[]const u8;

pub const MAX_CODE_BYTES: usize = 64 * 1024 * 1024;
const MAX_SYMBOLS: usize = 65536;
pub const HOST_BIT: u64 = 0x8000_0000_0000_0000;
pub fn hostId(bits: u64) ?u32 {
    return if ((bits & HOST_BIT) != 0) @intCast(bits & 0x7fff_ffff) else null;
}
pub const MetaMark = struct { types_len: usize, syms_len: usize };

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    types: ty.Table,
    code_bytes: usize = 0,
    live_units: usize = 0,
    hosts: std.ArrayList(machine.HostEntry) = .empty,
    sym_map: std.StringArrayHashMapUnmanaged(void) = .empty,
    symbols: struct { items: [][]const u8 = &.{} } = .{},
    src_resolver: ?SourceResolver = null,
    src_ctx: ?*anyopaque = null,
    err_line: u32 = 0,
    err_col: u32 = 0,
    err_span: u16 = 1,
    err_buf: [160]u8 = undefined,
    err_len: u8 = 0,
    err_origin_buf: [64]u8 = undefined,
    err_origin_len: u8 = 0,
    err_src_buf: [160]u8 = undefined,
    err_src_len: u8 = 0,

    pub fn errMsg(self: *const Runtime) []const u8 {
        return self.err_buf[0..self.err_len];
    }
    pub fn errOrigin(self: *const Runtime) []const u8 {
        return self.err_origin_buf[0..self.err_origin_len];
    }
    pub fn errSrcLine(self: *const Runtime) []const u8 {
        return self.err_src_buf[0..self.err_src_len];
    }
    pub fn setErrLoc(self: *Runtime, origin: []const u8, line: u32, col: u32, span: u16, src_line: []const u8) void {
        self.err_line = line;
        self.err_col = col;
        self.err_span = @max(@as(u16, 1), span);
        const olen = @min(origin.len, self.err_origin_buf.len);
        @memcpy(self.err_origin_buf[0..olen], origin[0..olen]);
        self.err_origin_len = @intCast(olen);
        const slen = @min(src_line.len, self.err_src_buf.len);
        @memcpy(self.err_src_buf[0..slen], src_line[0..slen]);
        self.err_src_len = @intCast(slen);
    }
    pub fn setErr(self: *Runtime, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.err_buf);
        w.print(fmt, args) catch {};
        self.err_len = @intCast(w.buffered().len);
    }
    pub fn setTypeErr(self: *Runtime, exp: TypeId, got: TypeId) void {
        var w: std.Io.Writer = .fixed(&self.err_buf);
        w.writeAll("expected ") catch {};
        self.types.formatType(exp, &w) catch {};
        w.writeAll(", got ") catch {};
        self.types.formatType(got, &w) catch {};
        self.err_len = @intCast(w.buffered().len);
    }

    pub fn init(gpa: std.mem.Allocator) !Runtime {
        return .{ .gpa = gpa, .types = try ty.Table.init(gpa) };
    }
    pub fn deinit(self: *Runtime) void {
        std.debug.assert(self.live_units == 0);
        self.rollback(.{ .types_len = 14, .syms_len = 0 });
        self.sym_map.deinit(self.gpa);
        self.hosts.deinit(self.gpa);
        self.types.deinit();
    }
    pub fn metaUsed(self: *const Runtime) usize {
        return self.types.meta_bytes;
    }
    pub fn mark(self: *const Runtime) MetaMark {
        return .{ .types_len = self.types.map.count(), .syms_len = self.sym_map.count() };
    }
    pub fn rollback(self: *Runtime, m: MetaMark) void {
        while (self.sym_map.count() > m.syms_len) {
            const s = self.sym_map.pop().?.key;
            self.types.meta_bytes -|= s.len;
            self.gpa.free(s);
        }
        self.symbols.items = self.sym_map.keys();
        self.types.rollback(m.types_len);
    }
    pub fn internSymbol(self: *Runtime, name: []const u8) !u32 {
        if (self.sym_map.getIndex(name)) |id| return @intCast(id);
        if (self.sym_map.count() >= MAX_SYMBOLS or self.types.meta_bytes + name.len > ty.MAX_META_BYTES) return error.OutOfMemory;
        const dup = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(dup);
        try self.sym_map.putNoClobber(self.gpa, dup, {});
        self.symbols.items = self.sym_map.keys();
        self.types.meta_bytes += name.len;
        return @intCast(self.sym_map.count() - 1);
    }
    pub fn registerAuthority(self: *Runtime, name: []const u8, sig: TypeId, func: HostFn, ctx: *anyopaque, is_async: bool) !u32 {
        if (self.hosts.items.len >= 64) return error.OutOfMemory;
        if (sig >= self.types.descs.items.len or self.types.descs.items[sig].kind != .fn_type) return error.InvalidType;
        const id: u32 = @intCast(self.hosts.items.len);
        try self.hosts.append(self.gpa, .{ .name = name, .sig = sig, .func = func, .ctx = ctx, .is_async = is_async });
        return id;
    }
    pub fn resolveHost(self: *Runtime, name: []const u8, allowed_grants: u64) compile_mod.CompileError!Binding {
        for (self.hosts.items, 0..) |h, i| if (std.mem.eql(u8, h.name, name)) {
            if (i >= 64 or (allowed_grants & (@as(u64, 1) << @intCast(i))) == 0) {
                self.setErr("host authority '{s}' denied", .{name});
                return error.AuthorityDenied;
            }
            return .{ .name = name, .ty = h.sig, .val = .{ .bits = HOST_BIT | @as(u64, @intCast(i)) } };
        };
        self.setErr("unknown host '{s}'", .{name});
        return error.UnboundIdentifier;
    }
    pub fn compile(self: *Runtime, src: []const u8, expected: ?TypeId, bindings: []const Binding) !*Fn {
        return compile_mod.compileWithGrants(self, self.gpa, src, expected, bindings, std.math.maxInt(u64), .none, null, std.math.maxInt(usize));
    }
    pub fn create(self: *Runtime, entry: *Fn, args: []const Value, allowance: Allowance) !*Machine {
        return Machine.create(self, entry, args, allowance);
    }
    pub fn borrowBytes(m: *const Machine, val: Value) ![]const u8 {
        if (val.ty == ty.SYMBOL) return if (val.bits < m.rt.symbols.items.len) m.rt.symbols.items[@intCast(val.bits)] else error.InvalidReference;
        if (val.ty != ty.TEXT) return error.TypeMismatch;
        return if (m.arena.isValidObj(val.bits) and heap.Arena.hdr(val.bits).ty == ty.TEXT) heap.Arena.bytes(val.bits) else error.InvalidReference;
    }
};
