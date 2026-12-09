const std = @import("std");
const h = @import("harness.zig");
const elu = h.elu;
const ty = h.ty;
const testing = h.testing;

test "isolation: spawned child has zero host grants" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var hc: h.host.HostCtx = .{ .io = threaded.io(), .gpa = testing.allocator };
    try h.host.registerAll(&rt, &hc);

    const f = try rt.compile(
        \\[spawn "[let now [import :host :sys/now]] [now]" nil [cast 100000 u64] [cast 2097152 u64]]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const st = try h.host.runMachine(m, 1_000_000);
    try testing.expect(st == .failed);
    try testing.expectEqualStrings("AuthorityDenied", st.failed.reason);
}

test "handles: ownership isolation and generation reuse rejection (issue #14)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const f = try rt.compile("nil", null, &.{});
    defer f.unit.release();
    const m1 = try rt.create(f, &.{}, .{});
    defer m1.close();
    const m2 = try rt.create(f, &.{}, .{});
    defer m2.close();

    var closed_count: usize = 0;
    const noopClose = struct {
        fn close(p: *anyopaque) void {
            const c: *usize = @ptrCast(@alignCast(p));
            c.* += 1;
        }
    }.close;

    const h1 = try m1.allocHostHandle(.{ .ptr = @ptrCast(&closed_count), .close_fn = noopClose, .tag = 1 });
    // m2 must not see m1's handle
    try testing.expectError(error.InvalidHandle, m2.getHostHandle(h1, 1));
    // Wrong tag rejected
    try testing.expectError(error.InvalidHandle, m1.getHostHandle(h1, 2));
    // Reclaim bumps generation; allocating again reuses slot with new generation, so stale h1 fails
    m1.reclaimHandle(h1);
    try testing.expectEqual(@as(usize, 1), closed_count);
    const h2 = try m1.allocHostHandle(.{ .ptr = @ptrCast(&closed_count), .close_fn = noopClose, .tag = 1 });
    try testing.expect(h1 != h2);
    try testing.expectError(error.InvalidHandle, m1.getHostHandle(h1, 1));
    _ = try m1.getHostHandle(h2, 1);
}
