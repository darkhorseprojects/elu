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
pub const Reply = machine.Reply;
pub const Machine = machine.Machine;
pub const Fn = emit.Fn;
pub const Binding = compile_mod.Binding;
pub const HostFn = machine.HostFn;
pub const SourceResolver = *const fn (ctx: *anyopaque, space: []const u8, name: []const u8) ?[]const u8;

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    types: ty.Table,
    pool: emit.CodePool,
    hosts: std.ArrayList(machine.HostEntry) = .empty,
    symbols: std.ArrayList([]const u8) = .empty,
    src_resolver: ?SourceResolver = null,
    src_ctx: ?*anyopaque = null,
    err_line: u32 = 0,
    err_col: u32 = 0,

    pub fn init(gpa: std.mem.Allocator) !Runtime {
        const ar = try gpa.create(std.heap.ArenaAllocator);
        ar.* = std.heap.ArenaAllocator.init(gpa);
        errdefer {
            ar.deinit();
            gpa.destroy(ar);
        }
        return .{ .gpa = gpa, .arena = ar, .types = try ty.Table.init(ar.allocator()), .pool = .{ .gpa = gpa } };
    }

    pub fn deinit(self: *Runtime) void {
        self.hosts.deinit(self.gpa);
        self.pool.deinit();
        self.arena.deinit();
        self.gpa.destroy(self.arena);
    }

    pub fn internSymbol(self: *Runtime, name: []const u8) !u32 {
        for (self.symbols.items, 0..) |s, i| if (std.mem.eql(u8, s, name)) return @intCast(i);
        const a = self.arena.allocator();
        const id: u32 = @intCast(self.symbols.items.len);
        try self.symbols.append(a, try a.dupe(u8, name));
        return id;
    }

    pub fn registerAuthority(self: *Runtime, name: []const u8, sig: TypeId, func: HostFn, ctx: *anyopaque, is_async: bool) !u32 {
        const id: u32 = @intCast(self.hosts.items.len);
        try self.hosts.append(self.gpa, .{ .name = name, .sig = sig, .func = func, .ctx = ctx, .is_async = is_async });
        return id;
    }

    pub fn resolveHost(self: *Runtime, name: []const u8, allowed_grants: u64) compile_mod.CompileError!Binding {
        for (self.hosts.items, 0..) |h, i| {
            if (std.mem.eql(u8, h.name, name)) {
                if (i >= 64 or (allowed_grants & (@as(u64, 1) << @intCast(i))) == 0) return error.AuthorityDenied;
                return .{ .name = name, .ty = h.sig, .val = .{ .bits = 0x8000_0000_0000_0000 | @as(u64, @intCast(i)) } };
            }
        }
        return error.UnboundIdentifier;
    }

    pub fn compile(self: *Runtime, src: []const u8, expected: ?TypeId, bindings: []const Binding) !*Fn {
        return compile_mod.compileWithGrants(self, src, expected, bindings, std.math.maxInt(u64));
    }

    pub fn create(self: *Runtime, entry: *Fn, args: []const Value, allowance: Allowance) !*Machine {
        return Machine.create(self, entry, args, allowance);
    }

    pub fn borrowBytes(m: *const Machine, val: Value) ![]const u8 {
        if (val.ty == ty.SYMBOL) return if (val.bits < m.rt.symbols.items.len) m.rt.symbols.items[@intCast(val.bits)] else error.InvalidReference;
        if (val.ty != ty.TEXT) return error.TypeMismatch;
        return if (m.arena.contains(val.bits)) heap.Arena.bytes(val.bits) else error.InvalidReference;
    }
};
