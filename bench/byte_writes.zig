pub fn run() u64 {
    var data: [65536]u8 = undefined;
    var sum: u64 = 0;
    for (&data, 0..) |*v, i| {
        v.* = @truncate(i);
        sum += v.*;
    }
    return sum;
}
