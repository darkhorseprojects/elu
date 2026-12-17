pub fn run() u64 {
    const a = "kittenkittenkittenkittenkittenkittenkittenkitten";
    const b = "sittingsittingsittingsittingsittingsittingsitting";
    var row: [b.len + 1]u64 = undefined;
    for (&row, 0..) |*v, i| v.* = i;
    for (a, 1..) |x, i| {
        var diagonal = row[0];
        row[0] = i;
        for (b, 1..) |y, j| {
            const top = row[j];
            row[j] = @min(top + 1, row[j - 1] + 1, diagonal + @as(u64, @intFromBool(x != y)));
            diagonal = top;
        }
    }
    return row[b.len];
}
