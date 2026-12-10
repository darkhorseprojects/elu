const std = @import("std");
const builtin = @import("builtin");
const ty = @import("type.zig");
const TypeId = ty.TypeId;

pub const PAGE: usize = std.heap.page_size_min;
pub const UNIT: usize = 16;
pub const HOST_BIT: u64 = 1 << 63;

pub const ObjHeader = extern struct { ty: u32, length: u32, extent: u32, rc: u32 };
comptime {
    std.debug.assert(@sizeOf(ObjHeader) == UNIT);
}

pub const BudgetAlloc = struct {
    backing: std.mem.Allocator,
    used: usize = 0,
    ctx: *anyopaque,
    avail_fn: *const fn (*anyopaque) u64,
    const vtable: std.mem.Allocator.VTable = .{ .alloc = bAlloc, .resize = bResize, .remap = std.mem.Allocator.noRemap, .free = bFree };
    pub fn allocator(self: *BudgetAlloc) std.mem.Allocator {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }
    fn bAlloc(p: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *BudgetAlloc = @ptrCast(@alignCast(p));
        if (len > self.avail_fn(self.ctx)) return null;
        const ptr = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.used += len;
        return ptr;
    }
    fn bResize(p: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *BudgetAlloc = @ptrCast(@alignCast(p));
        if (new_len > mem.len and (new_len - mem.len) > self.avail_fn(self.ctx)) return false;
        if (!self.backing.rawResize(mem, alignment, new_len, ra)) return false;
        self.used = self.used + new_len - mem.len;
        return true;
    }
    fn bFree(p: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *BudgetAlloc = @ptrCast(@alignCast(p));
        self.backing.rawFree(mem, alignment, ra);
        self.used -|= mem.len;
    }
};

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
    std.debug.assert((@intFromPtr(mem.ptr) & HOST_BIT) == 0);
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
pub fn vmRelease(slice: []align(PAGE) u8) void {
    if (builtin.os.tag == .windows) _ = Win.VirtualFree(slice.ptr, 0, 0x8000) else std.posix.munmap(slice);
}

const Worklist = struct {
    inline_buf: [64]u64 = undefined,
    inline_len: usize = 0,
    heap: std.ArrayList(u64) = .empty,
    gpa: std.mem.Allocator,

    fn deinit(self: *Worklist) void {
        self.heap.deinit(self.gpa);
    }
    fn push(self: *Worklist, ptr: u64) !void {
        if (ptr == 0 or (ptr & HOST_BIT) != 0) return;
        if (self.inline_len < self.inline_buf.len) {
            self.inline_buf[self.inline_len] = ptr;
            self.inline_len += 1;
        } else {
            try self.heap.append(self.gpa, ptr);
        }
    }
    fn pop(self: *Worklist) ?u64 {
        if (self.heap.items.len > 0) return self.heap.pop().?;
        if (self.inline_len > 0) {
            self.inline_len -= 1;
            return self.inline_buf[self.inline_len];
        }
        return null;
    }
};

pub const Pool = struct {
    gpa: std.mem.Allocator,
    used: std.atomic.Value(u64) = .init(0),

    pub inline fn payload(h: anytype) if (@TypeOf(h) == *ObjHeader) [*]u8 else [*]const u8 {
        return @as(if (@TypeOf(h) == *ObjHeader) [*]u8 else [*]const u8, @ptrCast(h)) + UNIT;
    }
    pub inline fn hdr(ptr: u64) *ObjHeader {
        return @ptrFromInt(ptr);
    }
    pub inline fn slots(ptr: u64) [*]u64 {
        return @ptrCast(@alignCast(payload(hdr(ptr))));
    }
    pub inline fn bytes(ptr: u64) []u8 {
        const h = hdr(ptr);
        return payload(h)[0..h.length];
    }
    pub inline fn isLive(ptr: u64) bool {
        return ptr != 0 and (ptr & HOST_BIT) == 0 and (ptr & (UNIT - 1)) == 0 and @atomicLoad(u32, &hdr(ptr).rc, .acquire) > 0;
    }

    pub fn alloc(self: *Pool, obj_ty: TypeId, length: u32, payload_bytes: usize, budget: u64) !*ObjHeader {
        const ext = std.mem.alignForward(usize, UNIT + payload_bytes, UNIT);
        if (ext > std.math.maxInt(u32)) return error.MemoryExhausted;
        var cur = self.used.load(.acquire);
        while (true) {
            const next = cur +| ext;
            if (next > budget) return error.MemoryExhausted;
            cur = self.used.cmpxchgWeak(cur, next, .acq_rel, .acquire) orelse break;
        }
        const raw = self.gpa.alignedAlloc(u8, .@"16", ext) catch {
            _ = self.used.fetchSub(ext, .release);
            return error.MemoryExhausted;
        };
        const h: *ObjHeader = @ptrCast(raw.ptr);
        h.* = .{ .ty = obj_ty, .length = length, .extent = @intCast(ext), .rc = 1 };
        @memset(raw[UNIT..ext], 0);
        return h;
    }
    pub inline fn retain(ptr: u64) void {
        if (ptr == 0 or (ptr & HOST_BIT) != 0) return;
        const rc_ptr = &hdr(ptr).rc;
        var cur = @atomicLoad(u32, rc_ptr, .monotonic);
        while (cur != std.math.maxInt(u32)) {
            std.debug.assert(cur > 0);
            cur = @cmpxchgWeak(u32, rc_ptr, cur, cur + 1, .monotonic, .monotonic) orelse return;
        }
    }
    fn pushSlotCb(wl: *Worklist, slot: *u64, _: TypeId) !void {
        try wl.push(slot.*);
    }
    pub fn release(self: *Pool, types: *const ty.Table, ptr: u64) void {
        if (ptr == 0 or (ptr & HOST_BIT) != 0) return;
        const first = hdr(ptr);
        if (@atomicLoad(u32, &first.rc, .acquire) == std.math.maxInt(u32)) return;
        if (@atomicRmw(u32, &first.rc, .Sub, 1, .acq_rel) != 1) return;

        var wl: Worklist = .{ .gpa = self.gpa };
        defer wl.deinit();
        types.forEachSlot(.ref, first.ty, first.length, payload(first), &wl, pushSlotCb) catch {};
        self.freeRaw(ptr);

        while (wl.pop()) |p| {
            const h = hdr(p);
            if (@atomicLoad(u32, &h.rc, .acquire) == std.math.maxInt(u32)) continue;
            if (@atomicRmw(u32, &h.rc, .Sub, 1, .acq_rel) != 1) continue;
            types.forEachSlot(.ref, h.ty, h.length, payload(h), &wl, pushSlotCb) catch {};
            self.freeRaw(p);
        }
    }
    pub fn freeRaw(self: *Pool, ptr: u64) void {
        const h = hdr(ptr);
        const ext: usize = h.extent;
        self.gpa.free(@as([*]align(16) u8, @ptrCast(@alignCast(h)))[0..ext]);
        _ = self.used.fetchSub(ext, .release);
    }
    pub fn containsPtr(types: *const ty.Table, ptr: u64, target: u64) bool {
        if (ptr == 0 or (ptr & HOST_BIT) != 0) return false;
        if (ptr == target) return true;
        var wl: Worklist = .{ .gpa = std.heap.page_allocator };
        defer wl.deinit();
        wl.push(ptr) catch return true;
        while (wl.pop()) |p| {
            if (p == target) return true;
            const h = hdr(p);
            // Fail-safe on OOM: conservatively report cycle/overlap.
            types.forEachSlot(.ref, h.ty, h.length, payload(h), &wl, pushSlotCb) catch return true;
        }
        return false;
    }
};
