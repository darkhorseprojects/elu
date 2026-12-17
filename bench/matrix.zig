pub fn run() u64 {
    var a: [256]u64 = undefined;
    var b: [256]u64 = undefined;
    for (0..256) |i| {
        a[i] = i % 11;
        b[i] = i % 7;
    }
    var sum: u64 = 0;
    for (0..16) |i| {
        for (0..16) |j| {
            var cell: u64 = 0;
            for (0..16) |k| cell += a[i * 16 + k] * b[k * 16 + j];
            sum += cell;
        }
    }
    return sum;
}
