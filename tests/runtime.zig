const std = @import("std");
const Task = @import("elu").Task;
test "native calls, loop and suspension" {
    const p = (try Task.Program.compile(":main [fn [] [let x 0] [while [< x 5] [set x [+ x 1]]] [yield x] [twice x]] :twice [fn [x] [* x 2]]", false)).?;
    defer p.release();
    const t = try Task.create(p, .{ .fuel = 1000, .memory = 4096, .auth = 0 });
    defer t.destroy();
    const y = t.step(1000, 0);
    try std.testing.expectEqual(Task.Tag.yield, y.tag);
    try std.testing.expectEqual(5, y.value);
    try std.testing.expectEqual(10, t.step(1000, 0).value);
}

test "COW and hysteresis return task memory" {
    const p = (try Task.Program.compile(":main [fn [] [let a [bytes 128]] [let b a] [yield] [put b 0 17] [yield] [while [> [len b] 32] [pop b]] [yield] [+ [get a 0] [get b 0]]]", false)).?;
    defer p.release();
    const t = try Task.create(p, .{ .fuel = 10000, .memory = 4096, .auth = 0 });
    defer t.destroy();
    try std.testing.expectEqual(Task.Tag.yield, t.step(10000, 0).tag);
    const single = t.used;
    try std.testing.expectEqual(Task.Tag.yield, t.step(10000, 0).tag);
    try std.testing.expectEqual(single * 2, t.used);
    try std.testing.expectEqual(Task.Tag.yield, t.step(10000, 0).tag);
    try std.testing.expectEqual(single * 2 - 64, t.used);
    try std.testing.expectEqual(Task.Tag.done, t.step(10000, 0).tag);
    try std.testing.expectEqual(0, t.used);
}

test "branch drops, returning arms and borrowed captures conserve ownership" {
    const p = (try Task.Program.compile(
        \\:pick [fn [flag bool]
        \\  [let a "alpha"] [let b "beta"]
        \\  [if flag [return a] [return b]] bytes]
        \\:main [fn []
        \\  [let x [pick true]]
        \\  [let y [pick false]]
        \\  [let f [fn [flag bool] [if flag x y] bytes]]
        \\  [let i 0]
        \\  [let total 0]
        \\  [while [< i 30]
        \\    [let s [f [= [% i 2] 0]]]
        \\    [set total [+ total [get s 0]]]
        \\    [put s 0 0]
        \\    [set i [+ i 1]]]
        \\  total]
    , false)).?;
    defer p.release();
    const t = try Task.create(p, .{ .fuel = 10000, .memory = 1024, .auth = 0 });
    defer t.destroy();
    var result = t.step(7, 0);
    while (result.tag == .quantum) result = t.step(7, 0);
    try std.testing.expectEqual(Task.Tag.done, result.tag);
    try std.testing.expectEqual(15 * ('a' + 'b'), result.value);
    try std.testing.expectEqual(0, t.used);
}

test "replay contains no native state" {
    const limits: Task.Limits = .{ .fuel = 5000, .memory = 4096, .auth = 1 };
    const p = (try Task.Program.compile(":main [fn [] [yield 99] [host 0 17]]", false)).?;
    defer p.release();
    const t = try Task.create(p, limits);
    defer t.destroy();
    for ([_]Task.Tag{ .quantum, .yield, .host, .done }, 0..) |tag, i| {
        const result = t.step(if (i == 0) 1 else 100, 42);
        try std.testing.expectEqual(tag, result.tag);
        var image: [1024]u8 = undefined;
        var copy: [1024]u8 = undefined;
        const n = t.save(&image);
        const r = try Task.restore(image[0..n], limits);
        defer r.destroy();
        try std.testing.expectEqualDeep(result, r.state);
        try std.testing.expectEqual(t.fuel, r.fuel);
        try std.testing.expectEqualSlices(u8, image[0..n], copy[0..r.save(&copy)]);
        try std.testing.expectError(error.InvalidImage, Task.restore(image[0 .. n - 1], limits));
    }
}

test "compile.run reserved capability" {
    const p = (try Task.Program.compile(":main [fn [] [host.compile.run \":main [fn [] 42]\" [node 1000 4096 0]]]", false)).?;
    defer p.release();
    for ([_]u64{ 0, 1 << 63 }) |auth| {
        const t = try Task.create(p, .{ .fuel = 2000, .memory = 200000, .auth = auth });
        defer t.destroy();
        const result = t.step(2000, 0);
        if (auth == 0) try std.testing.expectEqual(Task.Trap.authority, result.trap) else {
            try std.testing.expectEqual(42, result.value);
            try std.testing.expect(t.fuel > 1000);
            try std.testing.expectEqual(0, t.used);
        }
    }
}
