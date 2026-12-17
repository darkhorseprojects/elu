const std = @import("std");
const Reduce = @import("elu").Reduce;

test "preorder and independent checking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var r = try Reduce.init(arena.allocator(), ":main [fn [] [let i 0] [while [< i 5] [set i [+ i 1]]] [if [= i 5] [get \"hello\" 4] 0]]");
    const t = try r.reduce(0);
    try std.testing.expectEqual(20, @sizeOf(Reduce.Slot));
    try std.testing.expectEqual(1, r.s.loops.count());
    t[0].args[0] = 1;
    try std.testing.expectError(error.InvalidTape, r.verify());
    t[0].args[0] = 0;
    try r.verify();
    for (t) |v| if (v.op == .get) {
        try std.testing.expect(!v.flags.checked);
        const index = &t[v.args[1]];
        index.args[0] = 5;
        try std.testing.expectError(error.UnsafeAccess, r.verify());
        index.args[0] = 4;
    };
    try r.verify();
}

test "depth limit, malformed literals and types" {
    const Source = @import("elu").Source;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var deep: [512]u8 = undefined;
    @memset(deep[0..256], '[');
    @memset(deep[256..], ']');
    const s = try Source.parse(alloc, &deep);
    try std.testing.expectEqual(8, @sizeOf(Source.Item));
    try std.testing.expectEqual(256, s.next(0));
    try std.testing.expectError(error.TooDeep, Source.parse(alloc, &@as([257]u8, @splat('['))));
    try std.testing.expectError(error.BadEscape, Source.parse(alloc, "\"bad\\q\""));
    try std.testing.expectError(error.InvalidSource, Source.parse(alloc, "\xff"));
    const P = @import("elu").Task.Program;
    try std.testing.expectError(error.TypeMismatch, P.compile(":main [fn [] [+ 1 true]]", true));
    try std.testing.expectError(error.BadSlot, P.compile(":main [fn [] [field [node 1 2 3] 3]]", true));
    try std.testing.expectError(error.BadCall, P.compile(":f [fn [x] x] :main [fn [] [f 1.5]]", true));
}

test "induction proof requires nonwrapping step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "1", "9223372036854775807" }, 0..) |by, n| {
        var r = try Reduce.init(arena.allocator(), ":main [fn [] [let x [bytes 64]] [let i 1] [while [< i 32] [put x [* 2 i] [get x [- i 1]]] [set i [+ i " ++ by ++ "]]] 0]");
        const t = try r.reduce(0);
        try r.verify();
        var accesses: u32 = 0;
        for (t) |v| if (v.op == .get or v.op == .put) {
            accesses += 1;
            try std.testing.expectEqual(n == 1, v.flags.checked);
        };
        try std.testing.expectEqual(2, accesses);
    }
}

test "hot loops carry verified get and put proofs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ "byte_writes", "levenshtein", "matrix" }) |name| {
        const src = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "bench/" ++ name ++ ".elu", a, .limited(64000));
        var r = try Reduce.init(a, src);
        const t = try r.reduce(0);
        try r.verify();
        var count: usize = 0;
        for (t) |v| if (v.op == .put or v.op == .get) {
            count += 1;
            try std.testing.expect(!v.flags.checked);
            try std.testing.expect(v.flags.raw);
            if (v.op == .put) try std.testing.expect(t[v.args[0]].flags.unique);
        };
        try std.testing.expect(count > 0);
        if (@import("builtin").cpu.arch == .x86_64) {
            const p = (try @import("elu").Task.Program.compile(src, false)).?;
            defer p.release();
            const bytes = p.code;
            var loops: usize = 0;
            for (0..bytes.len - 12) |back| {
                if (bytes[back] != 0xe9) continue;
                const displacement = std.mem.readInt(i32, bytes[back + 1 ..][0..4], .little);
                const dest = @as(i64, @intCast(back)) + 5 + displacement;
                if (dest < 0 or dest + 13 >= back) continue;
                const head: usize = @intCast(dest);
                if (!std.mem.eql(u8, bytes[head..][0..3], &.{ 0x49, 0x81, 0xef })) continue;
                loops += 1;
                try std.testing.expectEqualSlices(u8, &.{ 0x0f, 0x8e }, bytes[head + 7 ..][0..2]);
                const cold = std.mem.readInt(i32, bytes[head + 9 ..][0..4], .little);
                try std.testing.expect(dest + 13 + cold > back);
                for (head + 13..back) |pc| {
                    if (bytes[pc] != 0xe8) continue;
                    const offset = std.mem.readInt(i32, bytes[pc + 1 ..][0..4], .little);
                    const target = @as(i64, @intCast(pc)) + 5 + offset;
                    try std.testing.expect(target < 0 or target >= 128);
                }
            }
            try std.testing.expectEqual(r.s.loops.count(), loops);
        }
    }
}

test "every argument contributes to its own loop summary" {
    const S = @import("elu").Source;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var r = try Reduce.init(arena.allocator(), ":a [fn [x bytes] [pop x]] :main [fn [] [let x [bytes 8]] [let i 0] [while [< i 8] [put x i i] [set i [+ i 1]]] [get x 1]]");
    const t = try r.reduce(1);
    try r.verify();
    for (t) |v| if (v.op == .put) {
        try std.testing.expect(!v.flags.checked);
    };
    var s = try S.parse(arena.allocator(), ":example [fn [] [while true [put left index right] [f first second third]] 0]");
    try s.declarations(arena.allocator());
    const summary = s.loops.values()[0];
    try std.testing.expect(summary.put_only & S.bit("left") != 0);
    for ([_][]const u8{ "index", "right", "first", "second", "third" }) |name| try std.testing.expect(summary.aliased & S.bit(name) != 0);
}
