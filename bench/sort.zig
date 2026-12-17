pub fn run() u64 {
    var xs: [256]u64 = undefined;
    for (&xs, 0..) |*x, i| x.* = i * 137 % 257;
    for (1..256) |i| {
        const v = xs[i];
        var j = i;
        while (j > 0 and xs[j - 1] > v) : (j -= 1) xs[j] = xs[j - 1];
        xs[j] = v;
    }
    var sum: u64 = 0;
    for (xs, 0..) |v, i| sum += v * i;
    return sum;
}
