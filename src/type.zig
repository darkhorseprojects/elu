const std = @import("std");

pub const TypeId = u32;
pub const UNIT: TypeId = 0;
pub const BOOL: TypeId = 1;
pub const SYMBOL: TypeId = 2;
pub const TEXT: TypeId = 3;
pub const NEVER: TypeId = 4;
pub const ANY: TypeId = 5;
pub const I64: TypeId = 6;
pub const U8: TypeId = 7;
pub const U16: TypeId = 8;
pub const U32: TypeId = 9;
pub const U64: TypeId = 10;
pub const F32: TypeId = 11;
pub const F64: TypeId = 12;
pub const HANDLE: TypeId = 13;

pub const Kind = enum(u8) { unit, bool, symbol, text, never, any, int, float, handle, node, fn_type, opt };
pub const Field = struct { name: []const u8 = "", ty: TypeId };
pub const Desc = struct { kind: Kind, signed: bool = false, bits: u8 = 0, inner: TypeId = 0, fields: []const Field = &.{} };

pub const Table = struct {
    alloc: std.mem.Allocator,
    descs: std.ArrayList(Desc) = .empty,

    pub fn init(arena_alloc: std.mem.Allocator) !Table {
        var t: Table = .{ .alloc = arena_alloc };
        try t.descs.appendSlice(arena_alloc, &[_]Desc{
            .{ .kind = .unit },                             .{ .kind = .bool, .bits = 1 },
            .{ .kind = .symbol, .bits = 32 },               .{ .kind = .text },
            .{ .kind = .never },                            .{ .kind = .any },
            .{ .kind = .int, .signed = true, .bits = 64 },  .{ .kind = .int, .signed = false, .bits = 8 },
            .{ .kind = .int, .signed = false, .bits = 16 }, .{ .kind = .int, .signed = false, .bits = 32 },
            .{ .kind = .int, .signed = false, .bits = 64 }, .{ .kind = .float, .bits = 32 },
            .{ .kind = .float, .bits = 64 },                .{ .kind = .handle, .bits = 64 },
        });
        return t;
    }

    pub fn isRef(self: *const Table, id: TypeId) bool {
        return switch (self.descs.items[id].kind) {
            .text, .any, .node, .fn_type, .opt => true,
            else => false,
        };
    }

    pub fn isVec(self: *const Table, id: TypeId) bool {
        const d = self.descs.items[id];
        return d.kind == .node and d.fields.len == 0;
    }

    pub fn isNumeric(self: *const Table, id: TypeId) bool {
        const k = self.descs.items[id].kind;
        return k == .int or k == .float;
    }

    pub fn bitWidth(self: *const Table, id: TypeId) u32 {
        const d = self.descs.items[id];
        return switch (d.kind) {
            .unit, .never => 0,
            .bool => 1,
            .int, .float, .symbol => d.bits,
            else => 64,
        };
    }

    pub fn payloadLen(self: *const Table, oty: TypeId, length: u32) usize {
        const d = self.descs.items[oty];
        return switch (d.kind) {
            .text => length,
            .node => if (d.fields.len == 0) (@as(usize, length) * self.bitWidth(d.inner) + 7) / 8 else d.fields.len * 8,
            .any, .opt => 8,
            .fn_type => (@as(usize, length) + 1) * 8,
            else => 0,
        };
    }

    fn visitSlot(p: [*]u8, st: TypeId, ctx: anytype, comptime cb: fn (@TypeOf(ctx), *u64, TypeId) anyerror!void) !void {
        var v = std.mem.readInt(u64, p[0..8], .little);
        try cb(ctx, &v, st);
        std.mem.writeInt(u64, p[0..8], v, .little);
    }

    pub fn forEachSlot(self: *const Table, comptime want: enum { ref, sym }, oty: TypeId, length: u32, pay: [*]u8, ctx: anytype, comptime cb: fn (@TypeOf(ctx), *u64, TypeId) anyerror!void) !void {
        const match = struct {
            fn ok(t: *const Table, id: TypeId) bool {
                return if (want == .ref) t.isRef(id) else id == SYMBOL;
            }
        }.ok;
        const d = self.descs.items[oty];
        switch (d.kind) {
            .node => if (d.fields.len == 0) {
                if (want == .ref and match(self, d.inner)) for (0..length) |i| try visitSlot(pay + i * 8, d.inner, ctx, cb);
            } else {
                for (d.fields, 0..) |f, i| if (match(self, f.ty)) try visitSlot(pay + i * 8, f.ty, ctx, cb);
            },
            .any => if (match(self, length)) try visitSlot(pay, length, ctx, cb),
            .opt => if (match(self, d.inner)) try visitSlot(pay, d.inner, ctx, cb),
            .fn_type => if (want == .ref) {
                const fp: *const @import("emit.zig").Fn = @ptrFromInt(std.mem.readInt(u64, pay[0..8], .little));
                for (fp.captures, 0..) |ct, i| if (match(self, ct)) try visitSlot(pay + (1 + i) * 8, ct, ctx, cb);
            },
            else => {},
        }
    }

    pub fn internInt(self: *Table, signed: bool, bits: u8) !TypeId {
        if (bits == 0 or bits > 64) return error.InvalidType;
        for (self.descs.items, 0..) |d, i| if (d.kind == .int and d.signed == signed and d.bits == bits) return @intCast(i);
        const id: TypeId = @intCast(self.descs.items.len);
        try self.descs.append(self.alloc, .{ .kind = .int, .signed = signed, .bits = bits });
        return id;
    }

    pub fn internNode(self: *Table, elem: TypeId) !TypeId {
        return self.intern(.node, &.{}, elem);
    }

    pub fn internOpt(self: *Table, elem: TypeId) !TypeId {
        return self.intern(.opt, &.{}, elem);
    }

    pub fn intern(self: *Table, kind: Kind, raw_fields: []const Field, inner: TypeId) !TypeId {
        for (self.descs.items, 0..) |d, i| {
            if (d.kind != kind or d.inner != inner or d.fields.len != raw_fields.len) continue;
            var eq = true;
            for (d.fields, raw_fields) |a, b| if (a.ty != b.ty or !std.mem.eql(u8, a.name, b.name)) {
                eq = false;
                break;
            };
            if (eq) return @intCast(i);
        }
        const fs = try self.alloc.alloc(Field, raw_fields.len);
        for (raw_fields, 0..) |f, i| fs[i] = .{ .name = if (f.name.len > 0) try self.alloc.dupe(u8, f.name) else "", .ty = f.ty };
        const id: TypeId = @intCast(self.descs.items.len);
        try self.descs.append(self.alloc, .{ .kind = kind, .inner = inner, .fields = fs });
        return id;
    }

    pub fn fieldIndex(self: *const Table, id: TypeId, name: []const u8) ?u32 {
        for (self.descs.items[id].fields, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return @intCast(i);
        return null;
    }
};
