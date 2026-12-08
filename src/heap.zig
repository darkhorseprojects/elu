const std = @import("std");
const builtin = @import("builtin");
const ty = @import("type.zig");
const TypeId = ty.TypeId;

pub const PAGE: usize = std.heap.page_size_min;
pub const UNIT: usize = 16;
pub const ObjHeader = extern struct { ty: u32, length: u32, extent: u32, scratch: u32 };
pub const Root = struct { slot: *u64, ty: TypeId };

const Win = struct {
    extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualProtect(*anyopaque, usize, u32, *u32) callconv(.winapi) i32;
    extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) callconv(.winapi) i32;
};

pub fn vmAlloc(len: usize, rw: bool) ![]align(PAGE) u8 {
    const n = std.mem.alignForward(usize, @max(len, PAGE), PAGE);
    if (builtin.os.tag == .windows) {
        const p = Win.VirtualAlloc(null, n, if (rw) 0x3000 else 0x2000, if (rw) 0x04 else 0x01) orelse return error.OutOfMemory;
        return @as([*]align(PAGE) u8, @ptrCast(@alignCast(p)))[0..n];
    }
    return std.posix.mmap(null, n, if (rw) .{ .READ = true, .WRITE = true } else .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return error.OutOfMemory;
}

pub fn vmProtect(slice: []align(PAGE) u8, exec: bool) !void {
    if (builtin.os.tag == .windows) {
        var old: u32 = 0;
        if (exec) {
            if (Win.VirtualProtect(slice.ptr, slice.len, 0x20, &old) == 0) return error.OutOfMemory;
        } else if (Win.VirtualAlloc(slice.ptr, slice.len, 0x1000, 0x04) == null) return error.OutOfMemory;
        return;
    }
    const prot: u32 = if (exec) 5 else 3;
    if (builtin.os.tag == .linux and !builtin.link_libc) {
        if (std.os.linux.errno(std.os.linux.mprotect(slice.ptr, slice.len, @bitCast(prot))) != .SUCCESS) return error.OutOfMemory;
    } else if (std.c.mprotect(slice.ptr, slice.len, @bitCast(prot)) != 0) return error.OutOfMemory;
}

pub fn vmRelease(slice: []align(PAGE) u8) void {
    if (builtin.os.tag == .windows) {
        _ = Win.VirtualFree(slice.ptr, 0, 0x8000);
        return;
    }
    std.posix.munmap(slice);
}

pub const Arena = struct {
    base: []align(PAGE) u8,
    committed: usize = 0,
    cursor: usize = 0,
    limit: usize = 0,
    gc_count: u64 = 0,
    next_gc: usize = 64 * 1024,

    pub fn reserve(max_bytes: usize) !Arena {
        const cap = std.mem.alignForward(usize, @max(max_bytes, 64 * 1024), PAGE);
        const mem = try vmAlloc(cap, false);
        errdefer vmRelease(mem);
        const init_sz = @min(cap, 64 * 1024);
        try vmProtect(mem[0..init_sz], false);
        return .{ .base = mem, .committed = init_sz, .limit = init_sz };
    }

    pub fn deinit(self: *Arena) void {
        vmRelease(self.base);
        self.base = &.{};
    }

    pub fn contains(self: *const Arena, ptr: u64) bool {
        const b = @intFromPtr(self.base.ptr);
        return ptr >= b and ptr < b + self.cursor;
    }

    pub fn payload(hdr_ptr: anytype) if (@TypeOf(hdr_ptr) == *ObjHeader) [*]u8 else [*]const u8 {
        return @as(if (@TypeOf(hdr_ptr) == *ObjHeader) [*]u8 else [*]const u8, @ptrCast(hdr_ptr)) + UNIT;
    }
    pub fn hdr(ptr: u64) *ObjHeader {
        return @ptrFromInt(ptr);
    }
    pub fn slots(ptr: u64) [*]u64 {
        return @ptrCast(@alignCast(payload(hdr(ptr))));
    }
    pub fn bytes(ptr: u64) []u8 {
        const h = hdr(ptr);
        return payload(h)[0..h.length];
    }

    fn objAt(self: *const Arena, off: usize) *ObjHeader {
        return @ptrCast(@alignCast(self.base.ptr + off));
    }

    pub fn allocate(self: *Arena, obj_ty: TypeId, length: u32, payload_bytes: usize) !*ObjHeader {
        const ext: usize = std.mem.alignForward(usize, UNIT + payload_bytes, UNIT);
        if (self.cursor + ext > self.limit) return error.NeedsGC;
        const h = self.objAt(self.cursor);
        h.* = .{ .ty = obj_ty, .length = length, .extent = @intCast(ext), .scratch = 0 };
        @memset(payload(h)[0 .. ext - UNIT], 0);
        self.cursor += ext;
        return h;
    }

    pub fn ensureLimit(self: *Arena, needed: usize, budget: u64) !void {
        const target = std.mem.alignForward(usize, self.cursor + needed, PAGE);
        if (target > budget or target > self.base.len) return error.MemoryExhausted;
        if (target > self.committed) {
            try vmProtect(@alignCast(self.base[self.committed..target]), false);
            self.committed = target;
        }
        self.limit = target;
    }

    const MarkCtx = struct { a: *Arena, wl: *std.ArrayList(usize), gpa: std.mem.Allocator };
    fn markCb(ctx: MarkCtx, slot: *u64, _: TypeId) !void {
        try ctx.a.markPtr(ctx.gpa, ctx.wl, slot.*);
    }
    fn rewriteCb(a: *Arena, slot: *u64, _: TypeId) !void {
        slot.* = a.forward(slot.*);
    }

    pub fn collect(self: *Arena, gpa: std.mem.Allocator, types: *const ty.Table, roots: []const Root, budget: u64) !void {
        self.gc_count += 1;
        var wl: std.ArrayList(usize) = .empty;
        defer wl.deinit(gpa);

        var off: usize = 0;
        while (off < self.cursor) {
            const h = self.objAt(off);
            h.scratch = 0;
            off += h.extent;
        }
        for (roots) |r| if (types.isRef(r.ty)) try self.markPtr(gpa, &wl, r.slot.*);
        while (wl.pop()) |o| {
            const h = self.objAt(o);
            try types.forEachSlot(.ref, h.ty, h.length, payload(h), MarkCtx{ .a = self, .wl = &wl, .gpa = gpa }, markCb);
        }

        var dst: usize = 0;
        off = 0;
        while (off < self.cursor) {
            const h = self.objAt(off);
            if (h.scratch == 1) {
                h.scratch = @intCast(dst + 1);
                dst += h.extent;
            }
            off += h.extent;
        }
        for (roots) |r| if (types.isRef(r.ty)) {
            r.slot.* = self.forward(r.slot.*);
        };
        off = 0;
        while (off < self.cursor) {
            const h = self.objAt(off);
            if (h.scratch != 0) try types.forEachSlot(.ref, h.ty, h.length, payload(h), self, rewriteCb);
            off += h.extent;
        }
        off = 0;
        while (off < self.cursor) {
            const h = self.objAt(off);
            const ext = h.extent;
            if (h.scratch != 0) {
                const nd = h.scratch - 1;
                h.scratch = 0;
                if (nd != off) std.mem.copyForwards(u8, self.base[nd .. nd + ext], self.base[off .. off + ext]);
            }
            off += ext;
        }
        self.cursor = dst;
        self.next_gc = @min(@as(usize, @intCast(budget)), @max(dst * 2, 64 * 1024));
    }

    fn markPtr(self: *Arena, gpa: std.mem.Allocator, wl: *std.ArrayList(usize), ptr: u64) !void {
        if (!self.contains(ptr)) return;
        const off: usize = @intCast(ptr - @intFromPtr(self.base.ptr));
        const h = self.objAt(off);
        if (h.scratch == 0) {
            h.scratch = 1;
            try wl.append(gpa, off);
        }
    }

    fn forward(self: *const Arena, ptr: u64) u64 {
        if (!self.contains(ptr)) return ptr;
        const base = @intFromPtr(self.base.ptr);
        const h = self.objAt(@intCast(ptr - base));
        return if (h.scratch != 0) base + (h.scratch - 1) else ptr;
    }
};
