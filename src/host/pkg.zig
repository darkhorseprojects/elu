const std = @import("std");
const Source = @import("../core/syntax.zig");
const Loader = @This();
const Str = []const u8;
gpa: std.mem.Allocator,
io: std.Io,
seen: std.StringHashMapUnmanaged(void) = .empty,
bundle: std.ArrayList(u8) = .empty,

pub fn read(l: *Loader, path: Str) !Str {
    return std.Io.Dir.cwd().readFileAlloc(l.io, path, l.gpa, .limited(16 << 20));
}
pub fn manifest(l: *Loader, path: Str) !Str {
    const s = try Source.parse(l.gpa, try l.read(path));
    var i: u32 = 0;
    while (i < s.items.items.len) {
        if (s.list(i) or i + 1 == s.items.items.len) return error.BadManifest;
        if (s.is(i, ":entry")) {
            const name = s.atom(i + 1);
            if (name.len < 3 or name[0] != '"' or std.mem.findAny(u8, name, "/\\") != null) return error.BadEntry;
            return std.fs.path.join(l.gpa, &.{ std.fs.path.dirname(path) orelse ".", name[1 .. name.len - 1] });
        }
        i = s.next(i + 1);
    }
    return error.MissingEntry;
}
pub fn load(l: *Loader, path: Str, embedded: ?Str) !void {
    const root = l.seen.count() == 0;
    if (l.seen.count() >= 256) return error.TooManyModules;
    if ((try l.seen.getOrPut(l.gpa, path)).found_existing) return;
    const src = embedded orelse try l.read(path);
    var s = try Source.parse(l.gpa, src);
    try s.declarations(l.gpa);
    var private: std.StringHashMapUnmanaged(void) = .empty;
    for (s.decls.items) |d| if (!d.exported and d.kind != .import) {
        try private.put(l.gpa, d.name, {});
    };
    const prefix = try std.fmt.allocPrint(l.gpa, "@{d}.", .{l.seen.count()});
    var start: usize = 0;
    var skip: u32 = 0;
    for (s.items.items, 0..) |item, index| {
        if (index < skip) continue;
        if (!root and s.is(@intCast(index), ":main")) {
            for (s.decls.items) |d| if (d.exported and d.body_idx == index + 1) {
                skip = s.next(d.body_idx);
                try l.bundle.appendSlice(l.gpa, src[start..item.pos]);
                start = if (skip == s.items.items.len) src.len else s.items.items[skip].pos;
                break;
            };
            if (index < skip) continue;
        }
        const word = s.atom(@intCast(index));
        if (word.len == 0) continue;
        if (word[0] == '@' or std.mem.startsWith(u8, word, ":@")) return error.ReservedName;
        if (!private.contains(word)) continue;
        try l.bundle.appendSlice(l.gpa, src[start..item.pos]);
        try l.bundle.appendSlice(l.gpa, prefix);
        start = item.pos;
    }
    try l.bundle.appendSlice(l.gpa, src[start..]);
    try l.bundle.append(l.gpa, '\n');
    for (s.decls.items) |d| if (d.kind == .import) {
        if (std.mem.findAny(u8, d.name, "/\\:") != null) return error.BadModule;
        if (std.mem.startsWith(u8, d.name, "std.")) {
            inline for (.{ "bytes", "crypto", "json", "math", "test", "text" }) |name| {
                if (std.mem.eql(u8, d.name[4..], name)) {
                    try l.load(d.name, @embedFile("std/" ++ name ++ ".elu"));
                    break;
                }
            } else return error.UnknownModule;
        } else {
            const file = try std.fmt.allocPrint(l.gpa, "{s}.elu", .{d.name});
            try l.load(try std.fs.path.join(l.gpa, &.{ std.fs.path.dirname(path) orelse ".", file }), null);
        }
    };
}
