const std = @import("std");
const h = @import("harness.zig");
const elu = h.elu;
const ty = h.ty;
const testing = h.testing;

test "host io: built-in blocking I/O yields asynchronously as .yield" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var hc: h.host.HostCtx = .{ .io = threaded.io(), .gpa = testing.allocator };
    try h.host.registerAll(&rt, &hc);

    const f = try rt.compile(
        \\[let sleep [import :host :sys/sleep]]
        \\[sleep [cast 1 u64]]
        \\42
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const st1 = try m.advance(100_000, null);
    try testing.expect(st1 == .yield);
    try testing.expectEqualStrings("sys/sleep", rt.hosts.items[st1.yield.host_id].name);
    const st2 = try m.advance(100_000, .{ .ty = ty.UNIT });
    try testing.expect(st2 == .done and @as(i64, @bitCast(st2.done.bits)) == 42);
}

test "http: HTTP/1.1 parser handles framing, line-anchored headers, and rejects truncation (#14)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var hc: h.host.HostCtx = .{ .io = threaded.io(), .gpa = testing.allocator };
    try h.host.registerAll(&rt, &hc);

    const f = try rt.compile(
        \\[let http [import :std :http]]
        \\[let parse [get http :parse]]
        \\[let r1 [parse [cast "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhelloEXTRA" [vec u8]]]]
        \\[let r2 [parse [cast "HTTP/1.1 201 Created\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n" [vec u8]]]]
        \\[let r3 [parse [cast "HTTP/1.1 200 OK\r\nX-Note: chunked\r\nContent-Length: 2\r\n\r\nok" [vec u8]]]]
        \\[let r4 [parse [cast "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nshort" [vec u8]]]]
        \\[let r5 [parse [cast "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nabc" [vec u8]]]]
        \\[if [= [get r1 :status] 200]
        \\  [if [= [cast [get r1 :body] text] "hello"]
        \\    [if [= [get r2 :status] 201]
        \\      [if [= [cast [get r2 :body] text] "abcde"]
        \\        [if [= [cast [get r3 :body] text] "ok"]
        \\          [if [= [get r4 :status] -1]
        \\            [= [get r5 :status] -1]
        \\            false]
        \\          false]
        \\        false]
        \\      false]
        \\    false]
        \\  false]
    , null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const st = try h.host.runMachine(m, 10_000_000);
    try testing.expect(st == .done and st.done.ty == ty.BOOL and st.done.bits == 1);
}

test "in-file test runner: rejects malformed :tests declarations safely" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    try testing.expectError(error.TestFailed, h.host.runInFileTests(&rt, "[node :tests 123]"));
    try testing.expectError(error.TestFailed, h.host.runInFileTests(&rt,
        \\[node :tests [node [node :name "bad" :fn [lambda [] 42 i64]]]]
    ));
    const n = try h.host.runInFileTests(&rt,
        \\[node :tests [node
        \\  [node :name "gc1" :fn [lambda [] [let _ [vec [cast 2048 u64] 1 i64]] true bool]]
        \\  [node :name "gc2" :fn [lambda [] [let _ [vec [cast 2048 u64] 2 i64]] true bool]]]]
    );
    try testing.expectEqual(@as(u64, 2), n);
}

test "host: runAll drives multiple async pending machines concurrently" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var hc: h.host.HostCtx = .{ .io = io, .gpa = testing.allocator };
    try h.host.registerAll(&rt, &hc);
    const f1 = try rt.compile("[let sl [import :host :sys/sleep]] [sl [cast 5000000 u64]] 11", null, &.{});
    defer f1.unit.release();
    const f2 = try rt.compile("[let sl [import :host :sys/sleep]] [sl [cast 5000000 u64]] 22", null, &.{});
    defer f2.unit.release();
    const m1 = try rt.create(f1, &.{}, .{});
    defer m1.close();
    const m2 = try rt.create(f2, &.{}, .{});
    defer m2.close();
    var list = [_]*elu.Machine{ m1, m2 };
    try h.host.runAll(io, testing.allocator, &list, 100_000);
    try testing.expect(m1.state == .done and @as(i64, @bitCast(m1.state.done.bits)) == 11);
    try testing.expect(m2.state == .done and @as(i64, @bitCast(m2.state.done.bits)) == 22);
}

test "host: readStdinLine returns owned copy independent of stdin_buf" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var hc: h.host.HostCtx = .{ .io = threaded.io(), .gpa = testing.allocator };
    const line_bytes = "hello-world\n";
    @memcpy(hc.stdin_buf[0..line_bytes.len], line_bytes);
    // Point stdin_rdr at a fixed-buffer reader over stdin_buf, then mutate stdin_buf after readStdinLine.
    hc.stdin_rdr = .{ .io = threaded.io(), .file = .stdin(), .interface = std.Io.Reader.fixed(hc.stdin_buf[0..line_bytes.len]) };
    const owned = (try hc.readStdinLine(testing.allocator)).?;
    defer testing.allocator.free(owned);
    @memset(hc.stdin_buf[0..line_bytes.len], 'X');
    try testing.expectEqualStrings("hello-world", owned);
}

test "host: runAll advances fast machine without blocking on slow yielded peer" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var hc: h.host.HostCtx = .{ .io = io, .gpa = testing.allocator };
    try h.host.registerAll(&rt, &hc);
    // Machine 1 sleeps 40ms then records monotonic time; Machine 2 sleeps 2ms then records monotonic time.
    const f_slow = try rt.compile(
        \\[let sl [import :host :sys/sleep]]
        \\[let mono [import :host :sys/monotonic]]
        \\[sl [cast 40000000 u64]]
        \\[mono]
    , null, &.{});
    defer f_slow.unit.release();
    const f_fast = try rt.compile(
        \\[let sl [import :host :sys/sleep]]
        \\[let mono [import :host :sys/monotonic]]
        \\[sl [cast 2000000 u64]]
        \\[mono]
    , null, &.{});
    defer f_fast.unit.release();
    const m_slow = try rt.create(f_slow, &.{}, .{});
    defer m_slow.close();
    const m_fast = try rt.create(f_fast, &.{}, .{});
    defer m_fast.close();
    var list = [_]*elu.Machine{ m_slow, m_fast };
    try h.host.runAll(io, testing.allocator, &list, 100_000);
    try testing.expect(m_slow.state == .done and m_fast.state == .done);
    // Fast machine must finish well before slow machine (not stalled behind slow machine's 40ms sleep).
    try testing.expect(m_fast.state.done.bits + 10_000_000 < m_slow.state.done.bits);
}
