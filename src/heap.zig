const std = @import("std");
const builtin = @import("builtin");
const ty = @import("type.zig");
const TypeId = ty.TypeId;

pub const PAGE: usize = std.heap.page_size_min;
pub const UNIT: usize = 16;
pub const ObjHeader = extern struct { ty: u32, length: u32, extent: u32, scratch: u32 };
pub const Root = struct { slot: *u64, ty: TypeId };

comptime {
    std.debug.assert(@sizeOf(ObjHeader) == UNIT);
    std.debug.assert(@offsetOf(ObjHeader, "ty") == 0);
    std.debug.assert(@offsetOf(ObjHeader, "length") == 4);
    std.debug.assert(@offsetOf(ObjHeader, "extent") == 8);
    std.debug.assert(@offsetOf(ObjHeader, "scratch") == 12);
}

const Win = struct {
    extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualProtect(*anyopaque, usize, u32, *u32) callconv(.winapi) i32;
    extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) callconv(.winapi) i32;
};

pub fn vmAlloc(len: usize, rw: bool) ![]align(PAGE) u8 {
    const n = std.mem.alignForward(usize, @max(len, PAGE), PAGE);
    const mem: []align(PAGE) u8 = if (builtin.os.tag == .windows) blk: {
        const p = Win.VirtualAlloc(null, n, if (rw) 0x3000 else 0x2000, if (rw) 0x04 else 0x01) orelse return error.OutOfMemory;
        break :blk @as([*]align(PAGE) u8, @ptrCast(@alignCast(p)))[0..n];
    } else std.posix.mmap(null, n, if (rw) .{ .READ = true, .WRITE = true } else .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return error.OutOfMemory;
    std.debug.assert((@intFromPtr(mem.ptr) & 0x8000_0000_0000_0000) == 0);
    return mem;
}

pub fn vmProtect(slice: []align(PAGE) u8, exec: bool) !void {
    if (builtin.os.tag == .windows) {
        var old: u32 = 0;
        const ok = if (exec) Win.VirtualProtect(slice.ptr, slice.len, 0x20, &old) != 0 else Win.VirtualAlloc(slice.ptr, slice.len, 0x1000, 0x04) != null;
        return if (ok) {} else error.OutOfMemory;
    }
    const prot: u32 = if (exec) 5 else 3;
    const ok = if (builtin.os.tag == .linux and !builtin.link_libc) std.os.linux.errno(std.os.linux.mprotect(slice.ptr, slice.len, @bitCast(prot))) == .SUCCESS else std.c.mprotect(slice.ptr, slice.len, @bitCast(prot)) == 0;
    if (!ok) return error.OutOfMemory;
}

pub fn vmDecommit(slice: []align(PAGE) u8) void {
    if (slice.len == 0) return;
    if (builtin.os.tag == .windows) {
        _ = Win.VirtualFree(slice.ptr, slice.len, 0x4000);
        return;
    }
    if (builtin.os.tag == .linux and !builtin.link_libc) {
        _ = std.os.linux.madvise(slice.ptr, slice.len, std.os.linux.MADV.DONTNEED);
        _ = std.os.linux.mprotect(slice.ptr, slice.len, .{});
    } else {
        std.posix.madvise(slice.ptr, slice.len, std.posix.MADV.DONTNEED) catch {};
        _ = std.c.mprotect(slice.ptr, slice.len, @bitCast(@as(u32, 0)));
    }
}

pub fn vmRelease(slice: []align(PAGE) u8) void {
    if (builtin.os.tag == .windows) _ = Win.VirtualFree(slice.ptr, 0, 0x8000) else std.posix.munmap(slice);
}

pub const Arena = struct {
    base: []align(PAGE) u8,
    valid: []u64 = &.{},
    committed: usize = 0,
    cursor: usize = 0,
    gc_count: u64 = 0,
    next_gc: usize = PAGE,

    pub fn reserve(alloc: std.mem.Allocator, max_bytes: usize) !Arena {
        const cap = std.mem.alignForward(usize, @max(max_bytes, PAGE), PAGE);
        const mem = try vmAlloc(cap, false);
        errdefer vmRelease(mem);
        const init_sz = @min(cap, PAGE);
        try vmProtect(mem[0..init_sz], false);
        const nw = (init_sz / UNIT + 63) / 64;
        const vb = try alloc.alloc(u64, nw);
        @memset(vb, 0);
        return .{ .base = mem, .valid = vb, .committed = init_sz, .next_gc = @min(@max(init_sz, 64 * 1024), max_bytes) };
    }
    pub fn deinit(self: *Arena, alloc: std.mem.Allocator) void {
        if (self.valid.len > 0) alloc.free(self.valid);
        vmRelease(self.base);
        self.base = &.{};
        self.valid = &.{};
    }
    pub fn contains(self: *const Arena, ptr: u64) bool {
        const b = @intFromPtr(self.base.ptr);
        return ptr >= b and ptr < b + self.cursor;
    }
    pub fn isValidObj(self: *const Arena, ptr: u64) bool {
        if (!self.contains(ptr)) return false;
        const off: usize = @intCast(ptr - @intFromPtr(self.base.ptr));
        if ((off & (UNIT - 1)) != 0) return false;
        const idx = off / UNIT;
        return (idx >> 6) < self.valid.len and (self.valid[idx >> 6] & (@as(u64, 1) << @intCast(idx & 63))) != 0;
    }
    fn setValid(self: *Arena, off: usize) void {
        const idx = off / UNIT;
        self.valid[idx >> 6] |= @as(u64, 1) << @intCast(idx & 63);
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
    pub fn objAt(self: *const Arena, off: usize) *ObjHeader {
        return @ptrCast(@alignCast(self.base.ptr + off));
    }

    pub fn validBytes(committed: usize) usize {
        return ((committed / UNIT + 63) / 64) * @sizeOf(u64);
    }

    pub fn allocate(self: *Arena, alloc: std.mem.Allocator, obj_ty: TypeId, length: u32, payload_bytes: usize, budget: u64) !*ObjHeader {
        const ext = std.mem.alignForward(usize, UNIT + payload_bytes, UNIT);
        const req = self.cursor + ext;
        if (req > budget or req > self.base.len) return error.MemoryExhausted;
        if (req > self.committed) {
            const target = @min(std.mem.alignForward(usize, req, PAGE), self.base.len);
            const nw = (target / UNIT + 63) / 64;
            const vb_add = (nw -| self.valid.len) * @sizeOf(u64);
            if (target +| vb_add > budget) return error.MemoryExhausted;
            if (nw > self.valid.len) {
                const nb = try alloc.realloc(self.valid, nw);
                @memset(nb[self.valid.len..], 0);
                self.valid = nb;
            }
            try vmProtect(@alignCast(self.base[self.committed..target]), false);
            self.committed = target;
        }
        const h = self.objAt(self.cursor);
        h.* = .{ .ty = obj_ty, .length = length, .extent = @intCast(ext), .scratch = 0 };
        @memset(payload(h)[0 .. ext - UNIT], 0);
        self.setValid(self.cursor);
        self.cursor = req;
        return h;
    }

    const MarkCtx = struct { a: *Arena, wl: *std.ArrayList(usize), alloc: std.mem.Allocator };
    fn markCb(ctx: MarkCtx, slot: *u64, _: TypeId) !void {
        try ctx.a.markPtr(ctx.alloc, ctx.wl, slot.*);
    }
    fn rewriteCb(a: *Arena, slot: *u64, _: TypeId) !void {
        slot.* = a.forward(slot.*);
    }

    pub fn collect(self: *Arena, alloc: std.mem.Allocator, types: *const ty.Table, roots: []const Root, budget: u64) !void {
        self.gc_count += 1;
        var wl: std.ArrayList(usize) = .empty;
        defer wl.deinit(alloc);

        var off: usize = 0;
        while (off < self.cursor) : (off += self.objAt(off).extent) self.objAt(off).scratch = 0;
        for (roots) |r| if (types.isRef(r.ty)) try self.markPtr(alloc, &wl, r.slot.*);
        while (wl.pop()) |o| {
            const h = self.objAt(o);
            try types.forEachSlot(.ref, h.ty, h.length, payload(h), MarkCtx{ .a = self, .wl = &wl, .alloc = alloc }, markCb);
        }

        var dst: usize = 0;
        off = 0;
        while (off < self.cursor) : (off += self.objAt(off).extent) {
            const h = self.objAt(off);
            if (h.scratch == 1) {
                h.scratch = @intCast(dst + 1);
                dst += h.extent;
            }
        }
        for (roots) |r| if (types.isRef(r.ty)) {
            r.slot.* = self.forward(r.slot.*);
        };
        off = 0;
        while (off < self.cursor) : (off += self.objAt(off).extent) {
            const h = self.objAt(off);
            if (h.scratch != 0) try types.forEachSlot(.ref, h.ty, h.length, payload(h), self, rewriteCb);
        }
        @memset(self.valid, 0);
        off = 0;
        while (off < self.cursor) {
            const h = self.objAt(off);
            const ext = h.extent;
            if (h.scratch != 0) {
                const nd = h.scratch - 1;
                h.scratch = 0;
                if (nd != off) std.mem.copyForwards(u8, self.base[nd .. nd + ext], self.base[off .. off + ext]);
                self.setValid(nd);
            }
            off += ext;
        }
        self.cursor = dst;
        const keep = @min(std.mem.alignForward(usize, @max(dst, PAGE), PAGE), self.committed);
        if (keep < self.committed) {
            vmDecommit(@alignCast(self.base[keep..self.committed]));
            self.committed = keep;
        }
        const b: usize = @intCast(@min(budget, self.base.len));
        self.next_gc = @min(b, @max(dst * 2, @min(b, 64 * 1024)));
    }

    fn markPtr(self: *Arena, alloc: std.mem.Allocator, wl: *std.ArrayList(usize), ptr: u64) !void {
        if (!self.contains(ptr)) return;
        const off: usize = @intCast(ptr - @intFromPtr(self.base.ptr));
        const h = self.objAt(off);
        if (h.scratch == 0) {
            h.scratch = 1;
            try wl.append(alloc, off);
        }
    }
    fn forward(self: *const Arena, ptr: u64) u64 {
        if (!self.contains(ptr)) return ptr;
        const base = @intFromPtr(self.base.ptr);
        const h = self.objAt(@intCast(ptr - base));
        return if (h.scratch != 0) base + (h.scratch - 1) else ptr;
    }
};
