const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const os = builtin.os.tag;
const windows = os == .windows;
pub const Pages = []align(std.heap.page_size_min) u8;
extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?[*]align(std.heap.page_size_min) u8;
extern "kernel32" fn VirtualProtect([*]u8, usize, u32, *u32) callconv(.winapi) i32;
extern "kernel32" fn VirtualFree([*]u8, usize, u32) callconv(.winapi) i32;
extern "kernel32" fn FlushInstructionCache(isize, [*]u8, usize) callconv(.winapi) i32;
extern fn __clear_cache(usize, usize) void;
extern "c" fn sys_icache_invalidate([*]u8, usize) void;
extern "c" fn pthread_jit_write_protect_np(c_int) void;

pub fn executable(bytes: []const u8) !Pages {
    const jit = os == .macos and builtin.cpu.arch == .aarch64;
    const pages = if (windows) (VirtualAlloc(null, bytes.len, 0x3000, 4) orelse return error.OutOfMemory)[0..bytes.len] else try posix.mmap(null, bytes.len, .{ .READ = true, .WRITE = true, .EXEC = jit }, if (jit) .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .JIT = true } else .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    errdefer release(pages);
    if (jit) pthread_jit_write_protect_np(0);
    @memcpy(pages, bytes);
    if (jit) pthread_jit_write_protect_np(1);
    if (windows) {
        var old: u32 = undefined;
        if (VirtualProtect(pages.ptr, pages.len, 0x20, &old) == 0 or FlushInstructionCache(-1, pages.ptr, pages.len) == 0) return error.Protection;
    } else {
        if (!jit and std.c.mprotect(pages.ptr, pages.len, .{ .READ = true, .EXEC = true }) != 0) return error.Protection;
        if (os == .macos) sys_icache_invalidate(pages.ptr, pages.len) else if (builtin.cpu.arch != .x86_64) __clear_cache(@intFromPtr(pages.ptr), @intFromPtr(pages.ptr) + pages.len);
    }
    return pages;
}
pub fn release(pages: Pages) void {
    if (windows) {
        _ = VirtualFree(pages.ptr, 0, 0x8000);
    } else posix.munmap(pages);
}
