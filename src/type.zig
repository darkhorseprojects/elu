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

pub const Kind = enum(u8) { unit, bool, symbol, text, never, any, int, float, handle, node, fn_type, opt, @"union" };
pub const Field = struct { name: []const u8 = "", ty: TypeId };
pub const Desc = struct { kind: Kind, signed: bool = false, bits: u8 = 0, inner: TypeId = 0, fields: []const Field = &.{} };
pub const MAX_META_BYTES: usize = 4 * 1024 * 1024;

pub fn hasInner(d: Desc) bool {
    return (d.kind == .node and d.fields.len == 0) or d.kind == .fn_type or d.kind == .opt;
}
pub fn maskBits(bits: u8) u64 {
    return if (bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
}
pub fn sext(raw: u64, bits: u8) i64 {
    return if (bits >= 64) @bitCast(raw) else @as(i64, @bitCast(raw << @intCast(64 - bits))) >> @intCast(64 - bits);
}
pub fn normScalar(d: Desc, raw: u64) u64 {
    return switch (d.kind) {
        .unit, .never => 0,
        .bool => raw & 1,
        .int => if (d.bits >= 64) raw else if (d.signed) @bitCast(sext(raw, d.bits)) else raw & maskBits(d.bits),
        .float => if (d.bits == 32) @as(u32, @truncate(raw)) else raw,
        else => raw,
    };
}

const DescCtx = struct {
    pub fn hash(_: DescCtx, k: Desc) u32 {
        var h = std.hash.Wyhash.init(0);
        h.update(&.{ @backingInt(k.kind), @intFromBool(k.signed), k.bits });
        h.update(std.mem.asBytes(&k.inner));
        for (k.fields) |f| {
            h.update(std.mem.asBytes(&f.ty));
            h.update(f.name);
            h.update(&.{0xff});
        }
        return @truncate(h.final());
    }
    pub fn eql(_: DescCtx, a: Desc, b: Desc, _: usize) bool {
        if (a.kind != b.kind or a.signed != b.signed or a.bits != b.bits or a.inner != b.inner or a.fields.len != b.fields.len) return false;
        for (a.fields, b.fields) |fa, fb| if (fa.ty != fb.ty or !std.mem.eql(u8, fa.name, fb.name)) return false;
        return true;
    }
};

pub const Table = struct {
    gpa: std.mem.Allocator,
    map: std.ArrayHashMapUnmanaged(Desc, void, DescCtx, true) = .empty,
    meta_bytes: usize = 0,
    mu: std.atomic.Mutex = .unlocked,

    pub fn lock(self: *Table) void {
        while (!self.mu.tryLock()) std.atomic.spinLoopHint();
    }
    pub fn unlock(self: *Table) void {
        self.mu.unlock();
    }
    pub inline fn get(self: *const Table, id: TypeId) Desc {
        return self.map.keys()[id];
    }
    pub inline fn count(self: *const Table) usize {
        return self.map.count();
    }

    pub fn init(gpa: std.mem.Allocator) !Table {
        var t: Table = .{ .gpa = gpa };
        errdefer t.deinit();
        const builtins = [_]Desc{
            .{ .kind = .unit },              .{ .kind = .bool, .bits = 1 },    .{ .kind = .symbol, .bits = 32 },              .{ .kind = .text },
            .{ .kind = .never },             .{ .kind = .any },                .{ .kind = .int, .signed = true, .bits = 64 }, .{ .kind = .int, .bits = 8 },
            .{ .kind = .int, .bits = 16 },   .{ .kind = .int, .bits = 32 },    .{ .kind = .int, .bits = 64 },                 .{ .kind = .float, .bits = 32 },
            .{ .kind = .float, .bits = 64 }, .{ .kind = .handle, .bits = 64 },
        };
        for (builtins) |b| try t.map.putNoClobber(gpa, b, {});
        return t;
    }
    pub fn deinit(self: *Table) void {
        self.rollback(14);
        self.map.deinit(self.gpa);
    }
    pub fn rollback(self: *Table, mark: usize) void {
        while (self.map.count() > mark) {
            const d = self.map.pop().?.key;
            for (d.fields) |f| if (f.name.len > 0) {
                self.meta_bytes -|= f.name.len;
                self.gpa.free(f.name);
            };
            if (d.fields.len > 0) {
                self.meta_bytes -|= d.fields.len * @sizeOf(Field);
                self.gpa.free(d.fields);
            }
            self.meta_bytes -|= @sizeOf(Desc);
        }
    }

    pub fn isRef(self: *const Table, id: TypeId) bool {
        return switch (self.get(id).kind) {
            .text, .any, .node, .fn_type, .opt, .@"union" => true,
            else => false,
        };
    }
    pub fn isBoxedOpt(self: *const Table, id: TypeId) bool {
        const d = self.get(id);
        return d.kind == .opt and (!self.isRef(d.inner) or self.get(d.inner).kind == .opt);
    }
    pub fn objMatches(self: *const Table, expected: TypeId, actual: TypeId) bool {
        const d = self.get(expected);
        return if (d.kind == .opt) (if (self.isBoxedOpt(expected)) actual == expected else actual == d.inner) else actual == expected;
    }
    pub fn isVec(self: *const Table, id: TypeId) bool {
        const d = self.get(id);
        return d.kind == .node and d.fields.len == 0;
    }
    pub fn isRecord(self: *const Table, id: TypeId) bool {
        const d = self.get(id);
        return d.kind == .node and d.fields.len > 0;
    }
    pub fn isNumeric(self: *const Table, id: TypeId) bool {
        const k = self.get(id).kind;
        return k == .int or k == .float;
    }
    pub fn bitWidth(self: *const Table, id: TypeId) u32 {
        const d = self.get(id);
        return switch (d.kind) {
            .unit, .never => 0,
            .bool => 1,
            .int, .float, .symbol => d.bits,
            else => 64,
        };
    }
    pub fn payloadLen(self: *const Table, oty: TypeId, length: u32) usize {
        const d = self.get(oty);
        return switch (d.kind) {
            .text => length,
            .node => if (d.fields.len == 0) (@as(usize, length) * self.bitWidth(d.inner) + 7) / 8 else d.fields.len * 8,
            .any, .opt, .@"union" => 8,
            .fn_type => (@as(usize, length) + 1) * 8,
            else => 0,
        };
    }

    fn visitSlot(p: [*]u8, st: TypeId, ctx: anytype, comptime cb: fn (@TypeOf(ctx), *u64, TypeId) anyerror!void) !void {
        var v = std.mem.readInt(u64, p[0..8], .little);
        try cb(ctx, &v, st);
        std.mem.writeInt(u64, p[0..8], v, .little);
    }
    pub fn forEachSlot(self: *const Table, comptime want: enum { ref, all }, oty: TypeId, length: u32, pay: [*]u8, ctx: anytype, comptime cb: fn (@TypeOf(ctx), *u64, TypeId) anyerror!void) !void {
        const d = self.get(oty);
        const match = struct {
            fn f(t: *const Table, tid: TypeId) bool {
                return want == .all or t.isRef(tid);
            }
        }.f;
        switch (d.kind) {
            .node => if (d.fields.len == 0) {
                if (self.isRef(d.inner)) {
                    for (0..length) |i| try visitSlot(pay + i * 8, d.inner, ctx, cb);
                } else if (want == .all and d.inner == SYMBOL) {
                    for (0..length) |i| {
                        var v: u64 = std.mem.readInt(u32, pay[i * 4 ..][0..4], .little);
                        try cb(ctx, &v, SYMBOL);
                        std.mem.writeInt(u32, pay[i * 4 ..][0..4], @intCast(v), .little);
                    }
                }
            } else for (d.fields, 0..) |f, i| if (match(self, f.ty)) try visitSlot(pay + i * 8, f.ty, ctx, cb),
            .any => if (match(self, length)) try visitSlot(pay, length, ctx, cb),
            .opt => if (match(self, d.inner)) try visitSlot(pay, d.inner, ctx, cb),
            .@"union" => if (length < d.fields.len and match(self, d.fields[length].ty)) try visitSlot(pay, d.fields[length].ty, ctx, cb),
            .fn_type => {
                const fp: *const @import("emit.zig").Fn = @ptrFromInt(std.mem.readInt(u64, pay[0..8], .little));
                for (fp.captures, 0..) |ct, i| if (match(self, ct)) try visitSlot(pay + (1 + i) * 8, ct, ctx, cb);
            },
            else => {},
        }
    }

    fn internKey(self: *Table, k: Desc) !TypeId {
        self.lock();
        defer self.unlock();
        if (self.map.getIndex(k)) |idx| return @intCast(idx);
        var add: usize = @sizeOf(Desc) + k.fields.len * @sizeOf(Field);
        for (k.fields) |f| add += f.name.len;
        if (self.meta_bytes + add > MAX_META_BYTES) return error.OutOfMemory;
        var fs: []Field = &.{};
        var done: usize = 0;
        errdefer if (fs.len > 0) {
            for (fs[0..done]) |f| if (f.name.len > 0) self.gpa.free(f.name);
            self.gpa.free(fs);
        };
        if (k.fields.len > 0) {
            fs = try self.gpa.alloc(Field, k.fields.len);
            for (k.fields, 0..) |f, i| {
                fs[i] = .{ .name = if (f.name.len > 0) try self.gpa.dupe(u8, f.name) else "", .ty = f.ty };
                done += 1;
            }
        }
        var d = k;
        d.fields = fs;
        try self.map.putNoClobber(self.gpa, d, {});
        self.meta_bytes += add;
        return @intCast(self.map.count() - 1);
    }
    pub fn internInt(self: *Table, signed: bool, bits: u8) !TypeId {
        return if (bits == 0 or bits > 64) error.InvalidType else self.internKey(.{ .kind = .int, .signed = signed, .bits = bits });
    }
    pub fn internNode(self: *Table, elem: TypeId) !TypeId {
        return self.internKey(.{ .kind = .node, .inner = elem });
    }
    pub fn internOpt(self: *Table, elem: TypeId) !TypeId {
        return self.internKey(.{ .kind = .opt, .inner = elem });
    }
    pub fn intern(self: *Table, kind: Kind, raw_fields: []const Field, inner: TypeId) !TypeId {
        return self.internKey(.{ .kind = kind, .inner = inner, .fields = raw_fields });
    }
    pub fn fieldIndex(self: *const Table, id: TypeId, name: []const u8) ?u32 {
        for (self.get(id).fields, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return @intCast(i);
        return null;
    }
    pub fn formatType(self: *const Table, id: TypeId, w: *std.Io.Writer) anyerror!void {
        if (id >= self.count()) return w.writeAll("?");
        const d = self.get(id);
        switch (d.kind) {
            .unit => try w.writeAll("void"),
            .bool => try w.writeAll("bool"),
            .symbol => try w.writeAll("symbol"),
            .text => try w.writeAll("text"),
            .never => try w.writeAll("never"),
            .any => try w.writeAll("any"),
            .handle => try w.writeAll("handle"),
            .int => try w.print("{c}{d}", .{ @as(u8, if (d.signed) 'i' else 'u'), d.bits }),
            .float => try w.print("f{d}", .{d.bits}),
            .opt => {
                try w.writeByte('?');
                try self.formatType(d.inner, w);
            },
            .@"union" => {
                try w.writeAll("[union");
                for (d.fields) |f| {
                    try w.print(" :{s} ", .{f.name});
                    try self.formatType(f.ty, w);
                }
                try w.writeByte(']');
            },
            .node => if (d.fields.len == 0) {
                try w.writeAll("[list ");
                try self.formatType(d.inner, w);
                try w.writeByte(']');
            } else {
                try w.writeAll("[node");
                for (d.fields) |f| {
                    try w.writeByte(' ');
                    if (f.name.len > 0) try w.print(":{s} ", .{f.name});
                    try self.formatType(f.ty, w);
                }
                try w.writeByte(']');
            },
            .fn_type => {
                try w.writeAll("[fn [");
                for (d.fields, 0..) |f, i| {
                    if (i > 0) try w.writeByte(' ');
                    try self.formatType(f.ty, w);
                }
                try w.writeAll("] ");
                try self.formatType(d.inner, w);
                try w.writeByte(']');
            },
        }
    }
};
