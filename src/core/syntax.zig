const std = @import("std");
const Source = @This();
pub const Item = packed struct { pos: u32, next: u32 };
pub const Decl = struct { name: []const u8, body_idx: u32, exported: bool, kind: enum { value, alias, import } = .value };
pub const LoopSummary = struct {
    mutated: u64 = 0,
    put_only: u64 = 0,
    resized: u64 = 0,
    aliased: u64 = 0,
};

src: []const u8,
items: std.ArrayList(Item) = .empty,
decls: std.ArrayList(Decl) = .empty,
loops: std.AutoArrayHashMapUnmanaged(u32, LoopSummary) = .empty,
aliases: std.StringHashMapUnmanaged(u32) = .empty,

pub fn bit(name: []const u8) u64 {
    return @as(u64, 1) << @as(u6, @truncate(std.hash.Wyhash.hash(0, name)));
}

pub fn form(s: Source, i: u32, h: []const u8) bool {
    return s.list(i) and i + 1 < s.next(i) and s.is(i + 1, h);
}

pub fn unquote(s: Source, gpa: std.mem.Allocator, i: u32) ![]const u8 {
    const a = s.atom(i);
    if (a.len < 2 or a[0] != '"') return error.ExpectedString;
    const buf = try gpa.alloc(u8, a.len - 2);
    var n: usize = 0;
    var j: usize = 1;
    while (j < a.len - 1) : (j += 1) {
        var ch = a[j];
        if (ch == '\\') {
            j += 1;
            ch = switch (a[j]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                else => a[j],
            };
        }
        buf[n] = ch;
        n += 1;
    }
    return buf[0..n];
}

pub fn next(s: Source, i: u32) u32 {
    return s.items.items[i].next;
}
pub fn list(s: Source, i: u32) bool {
    return s.src[s.items.items[i].pos] == '[';
}
fn end(src: []const u8, i: usize) !usize {
    var j = i;
    if (src[i] == '"') {
        j += 1;
        while (j < src.len) : (j += 1) switch (src[j]) {
            '"' => return j + 1,
            '\\' => {
                j += 1;
                if (j == src.len or std.mem.findScalar(u8, "nrt\"\\", src[j]) == null) return error.BadEscape;
            },
            0...31 => return error.BadString,
            else => {},
        };
        return error.BadString;
    }
    while (j < src.len) : (j += 1) switch (src[j]) {
        ' ', '\t', '\r', '\n', ';', '[', ']', '"' => break,
        else => |c| if (c < 32 or c == 127) return error.BadToken,
    };
    return j;
}
pub fn atom(s: Source, i: u32) []const u8 {
    const start = s.items.items[i].pos;
    return s.src[start .. end(s.src, start) catch unreachable];
}
pub fn is(s: Source, i: u32, name: []const u8) bool {
    return i < s.items.items.len and std.mem.eql(u8, s.atom(i), name);
}
pub fn nameAt(s: Source, i: u32) ![]const u8 {
    const a = s.atom(i);
    if (a.len == 0 or a[0] == '"' or a[0] == ':' or std.ascii.isDigit(a[0])) return error.InvalidName;
    return a;
}
pub fn count(s: Source, start: u32, stop: u32) usize {
    var i = start;
    var n: usize = 0;
    while (i < stop) : (i = s.next(i)) n += 1;
    return n;
}
pub fn parse(gpa: std.mem.Allocator, src: []const u8) !Source {
    if (src.len >= std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(src)) return error.InvalidSource;
    var s: Source = .{ .src = src };
    var stack: [256]u32 = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        const id: u32 = @intCast(s.items.items.len);
        switch (src[i]) {
            ' ', '\r', '\t', '\n' => i += 1,
            ';' => while (i < src.len and src[i] != '\n') {
                i += 1;
            },
            ']' => {
                if (depth == 0) return error.UnexpectedClose;
                depth -= 1;
                s.items.items[stack[depth]].next = id;
                i += 1;
            },
            else => |c| {
                try s.items.append(gpa, .{ .pos = @intCast(i), .next = id + 1 });
                if (c == '[') {
                    if (depth == stack.len) return error.TooDeep;
                    stack[depth] = id;
                    depth += 1;
                    i += 1;
                } else i = try end(src, i);
            },
        }
    }
    if (depth != 0) return error.UnclosedList;
    return s;
}

pub fn declarations(s: *Source, gpa: std.mem.Allocator) !void {
    var i: u32 = 0;
    while (i < s.items.items.len) : (i = s.next(i)) {
        if (!s.list(i)) {
            const a = s.atom(i);
            if (a.len < 2 or a[0] != ':' or i + 1 == s.items.items.len) return error.ExpectedExport;
            i += 1;
            const type_decl = s.form(i, "type");
            if (type_decl and s.count(i + 2, s.next(i)) != 1) return error.InvalidType;
            try s.decls.append(gpa, .{ .name = a[1..], .body_idx = if (type_decl) i + 2 else i, .exported = true, .kind = if (type_decl) .alias else .value });
        } else {
            const n = s.count(i + 1, s.next(i));
            if (n == 2 and s.is(i + 1, "import")) {
                try s.decls.append(gpa, .{ .name = try s.nameAt(i + 2), .body_idx = i + 2, .exported = false, .kind = .import });
            } else if (n == 3 and (s.is(i + 1, "let") or s.is(i + 1, "type"))) {
                try s.decls.append(gpa, .{ .name = try s.nameAt(i + 2), .body_idx = i + 3, .exported = false, .kind = if (s.is(i + 1, "let")) .value else .alias });
            } else return error.InvalidDeclaration;
        }
    }
    for (s.decls.items) |d| if (d.kind == .alias) {
        if (s.aliases.contains(d.name)) return error.DuplicateName;
        try s.aliases.put(gpa, d.name, d.body_idx);
    };
    var active: [256]usize = undefined;
    var depth: usize = 0;
    for (s.items.items, 0..) |_, index| {
        const k: u32 = @intCast(index);
        while (depth != 0 and k >= s.next(s.loops.keys()[active[depth - 1]])) depth -= 1;
        if (s.form(k, "while")) {
            active[depth] = s.loops.count();
            depth += 1;
            try s.loops.put(gpa, k, .{});
        }
        if (depth == 0 or s.list(k)) continue;
        const mask = bit(s.atom(k));
        const first = k >= 2 and s.list(k - 2) and s.next(k - 2) > k;
        const put = first and s.is(k - 1, "put");
        const mut = put or (first and (s.is(k - 1, "set") or s.is(k - 1, "pop")));
        for (active[0..depth]) |id| {
            const summary = &s.loops.values()[id];
            if (mut) {
                summary.mutated |= mask;
                if (!put) summary.resized |= mask;
            } else summary.aliased |= mask;
        }
    }
    for (s.loops.values()) |*summary| summary.put_only = summary.mutated & ~summary.resized;
}
