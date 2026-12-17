const std = @import("std");
const Loader = @import("host/pkg.zig");
pub const Task = @import("core/task.zig");
pub const Reduce = @import("core/reduce.zig");
pub const Source = @import("core/syntax.zig");
comptime {
    _ = Task;
}

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        std.debug.print("elu: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}
fn run(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const Command = enum { run, check, @"test", pkg, fmt };
    if (args.len < 3) return error.ExpectedCommandAndPath;
    const cmd = std.meta.stringToEnum(Command, args[1]) orelse return error.UnknownCommand;
    const out = std.Io.File.stdout();
    var failed = false;
    for (args[2..]) |path| {
        var l: Loader = .{ .gpa = a, .io = init.io };
        const input = if (cmd == .fmt) try l.read(path) else "";
        if (cmd == .fmt) {
            _ = try Source.parse(a, input);
            try l.bundle.appendSlice(a, @embedFile("tools/fmt.elu"));
        } else try l.load(try std.fs.path.resolve(a, &.{if (cmd == .pkg) try l.manifest(path) else path}), null);
        var r = try Reduce.init(a, l.bundle.items);
        const first = r.m.funcs.items.len;
        const testing = cmd == .@"test";
        if (testing or cmd == .check) {
            const s = r.s;
            for (s.decls.items) |decl| {
                const i = decl.body_idx;
                if (!decl.exported or decl.kind != .value) continue;
                if (!s.form(i, "test.Test")) {
                    if (!s.form(i, "node") or !s.aliases.contains("Test") or s.count(i + 2, s.next(i)) != 2) continue;
                    const run_id = s.next(i + 2);
                    if (!s.form(run_id, "fn") and !r.m.names.contains(s.atom(run_id))) continue;
                }
                if (s.count(i + 2, s.next(i)) != 2 or !std.mem.startsWith(u8, s.atom(i + 2), "\"")) {
                    if (s.form(i, "test.Test")) return error.InvalidTest;
                    continue;
                }
                const sig = try r.intern(.{ .kind = .function, .fields = &.{}, .result = .i64 });
                const id = try r.declare(.{ .start = i, .end = s.next(i), .sig = sig, .test_name = try s.unquote(a, i + 2) });
                if (testing) r.m.main = id;
            }
        }
        const end = r.m.funcs.items.len;
        if (testing and end == first) continue;
        const p = try Task.Program.build(&r, cmd == .check) orelse continue;
        defer p.release();
        for ((if (testing) first else @as(usize, p.root))..(if (testing) end else @as(usize, p.root) + 1)) |index| {
            const t = try Task.create(p, .{ .fuel = 1000000000, .memory = 64 << 20, .auth = if (cmd == .fmt) 3 else 0 });
            defer t.destroy();
            t.entry = @intCast(index);
            var reply: u64 = 0;
            var output: std.ArrayList(u8) = .empty;
            while (true) {
                const result = t.step(1000000, reply);
                reply = 0;
                if (testing and (result.tag == .done or result.tag == .trap)) {
                    const ok = result.tag == .done and result.value == 0;
                    std.debug.print("{s} {s}: {s} ({s})\n", .{ if (ok) "PASS" else "FAIL", path, r.m.funcs.items[index].test_name.?, @tagName(result.trap) });
                    failed = failed or !ok;
                    break;
                }
                switch (result.tag) {
                    .trap => {
                        std.debug.print("{s}: {s}\n", .{ path, @tagName(result.trap) });
                        return error.Trap;
                    },
                    .host => reply = try @import("host").format(input, &output, a, result),
                    .quantum => {},
                    .yield, .done => {
                        if (cmd == .run or cmd == .pkg) try out.writeStreamingAll(init.io, try std.fmt.allocPrint(a, "{d}\n", .{@as(i64, @bitCast(result.value))}));
                        if (result.tag == .done) break;
                    },
                }
            }
            if (cmd == .fmt) try out.writeStreamingAll(init.io, output.items);
        }
    }
    if (failed) return error.TestsFailed;
}
