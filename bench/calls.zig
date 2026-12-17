pub fn run() u64 {
    var sum: u64 = 0;
    for (0..100000) |i| sum += mix(i);
    return sum;
}
noinline fn mix(i: u64) u64 {
    return (i + 17) ^ 31;
}
