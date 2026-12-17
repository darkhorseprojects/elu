const std = @import("std");
pub fn permitted(auth: u64, request: u64) bool {
    return request < 64 and auth & (@as(u64, 1) << @intCast(request)) != 0;
}
pub fn resolve(h: []const u8) ?u16 {
    if (std.mem.eql(u8, h, "host")) return 0;
    if (std.mem.eql(u8, h, "host.compile.run")) return 63;
    return null;
}
pub fn valid(id: u16, a: anytype, b: @TypeOf(a), spec: @TypeOf(a)) bool {
    return if (id == 63) a == .bytes and b == spec else id == 0 and a == .i64 and b == .i64;
}
pub fn dispatch(t: anytype, id: u64, a: u64, b: u64) u64 {
    const Task = @TypeOf(t.*);
    if (id == 63) {
        if (!permitted(t.limits.auth, 63) or t.depth != 0) t.fail(.authority);
        const source: *Task.Allocation = @ptrFromInt(a);
        const spec: *Task.Allocation = @ptrFromInt(b);
        const limits: Task.Limits = .{ .fuel = spec.get(0), .memory = spec.get(1), .auth = t.limits.auth & spec.get(2) & ~(@as(u64, 1) << 63) };
        if (limits.fuel == 0 or limits.fuel >= t.fuel) t.fail(.fuel);
        if (limits.memory > t.limits.memory - t.used or t.limits.memory - t.used - limits.memory < 65536 + @sizeOf(Task)) t.fail(.memory);
        t.fuel -= limits.fuel;
        t.used += limits.memory + 65536 + @sizeOf(Task);
        t.compile_request = .{ .source = source.data[0..source.len], .limits = limits };
        t.suspendAt(.{});
        return t.reply;
    }
    if (!permitted(t.limits.auth, a)) t.fail(.authority);
    t.suspendAt(.{ .tag = .host, .request = a, .value = b });
    return t.reply;
}
pub fn compile(t: anytype) bool {
    const Task = @TypeOf(t.*);
    const request = t.compile_request orelse return false;
    t.compile_request = null;
    defer t.used -= request.limits.memory + 65536 + @sizeOf(Task);
    const p = (Task.Program.compile(request.source, false) catch null) orelse {
        t.state = .{ .tag = .trap, .trap = .assertion };
        return false;
    };
    defer p.release();
    const child = Task.create(p, request.limits) catch {
        t.state = .{ .tag = .trap, .trap = .memory };
        return false;
    };
    defer child.destroy();
    child.depth = t.depth + 1;
    var result = child.step(child.fuel, 0);
    while (result.tag == .yield or result.tag == .quantum) result = child.step(@max(1, child.fuel), 0);
    t.fuel += child.fuel;

    if (result.tag != .done) {
        t.state = if (result.tag == .trap) result else .{ .tag = .trap, .trap = .authority };
        return false;
    }
    t.reply = result.value;

    return true;
}
pub fn format(input: []const u8, output: *std.ArrayList(u8), a: std.mem.Allocator, result: anytype) !u64 {
    if (result.request == 0) return if (result.value < input.len) input[result.value] else std.math.maxInt(u64);
    if (result.request != 1 or result.value > 255) return error.InvalidOutput;
    try output.append(a, @intCast(result.value));
    return 0;
}
