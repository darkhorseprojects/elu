pub fn run() u64 {
    var x: f64 = 0;
    for (0..100000) |i| x += 0.5 * @as(f64, @floatFromInt(i));
    return @intFromFloat(x);
}
