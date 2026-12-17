pub fn run() u64 {
    const Sha = @import("std").crypto.hash.sha2.Sha256;
    var digest: [32]u8 = undefined;
    Sha.hash("abc", &digest, .{});
    for (1..100) |_| {
        const last = digest;
        Sha.hash(&last, &digest, .{});
    }
    var sum: u64 = 0;
    for (digest) |b| sum += b;
    return sum;
}
