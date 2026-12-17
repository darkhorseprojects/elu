const std = @import("std");
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    inline for (.{ .{ "byte_writes", @import("byte_writes.zig") }, .{ "calls", @import("calls.zig") }, .{ "f64_loop", @import("f64_loop.zig") }, .{ "levenshtein", @import("levenshtein.zig") }, .{ "matrix", @import("matrix.zig") }, .{ "sha256", @import("sha256.zig") }, .{ "sort", @import("sort.zig") }, .{ "sum_checked", @import("sum_checked.zig") } }) |entry| {
        const name = entry[0];
        if (std.mem.eql(u8, args[1], name)) {
            const result = entry[1].run();
            try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(a, "{d}\n", .{result}));
            return;
        }
    }
    return error.UnknownBenchmark;
}
