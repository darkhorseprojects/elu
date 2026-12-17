pub fn run() u64 {
    var s: u64 = 0;
    for (0..100000) |i| s = @import("std").math.add(u64, s, i) catch unreachable;
    return s;
}
