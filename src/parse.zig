const std = @import("std");
const elu = @import("elu.zig");
const ty = @import("type.zig");

pub const MAX_COMPILE_DEPTH: usize = 128;
pub const CompileError = error{ SyntaxError, UnboundIdentifier, TypeMismatch, ArityMismatch, InvalidForm, InvalidType, AuthorityDenied, InvalidUtf8, OutOfMemory };
pub const NodeKind = enum { list, ident, sym, str, raw, int, flt };
pub const Node = struct { kind: NodeKind, text: []const u8 = "", items: []const Node = &.{}, off: u32 = 0, len: u16 = 1 };

pub fn lineAt(src: []const u8, off: usize) u32 {
    return @intCast(std.mem.count(u8, src[0..@min(off, src.len)], "\n") + 1);
}

pub fn captureErr(src: []const u8, off_u32: u32, span_u16: u16, diag: *elu.Diag, origin: []const u8) void {
    const off = @min(@as(usize, off_u32), src.len);
    const pre = src[0..off];
    const line_start: usize = if (std.mem.lastIndexOfScalar(u8, pre, '\n')) |nl| nl + 1 else 0;
    const line_end: usize = std.mem.indexOfScalarPos(u8, src, line_start, '\n') orelse src.len;
    diag.setLoc(origin, @intCast(std.mem.count(u8, pre, "\n") + 1), @intCast(off - line_start + 1), @intCast(@min(@as(usize, span_u16), @max(@as(usize, 1), line_end -| off))), src[line_start..line_end]);
}

pub const Parser = struct {
    alloc: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    depth: usize = 0,
    err_off: u32 = 0,
    err_len: u16 = 1,

    fn skipWs(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') self.pos += 1 else if (c == '#') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            } else break;
        }
    }
    pub fn parseList(self: *Parser, until_close: bool) CompileError![]const Node {
        var out: std.ArrayList(Node) = .empty;
        while (true) {
            self.skipWs();
            if (self.pos >= self.src.len) {
                self.err_off = @intCast(self.src.len);
                self.err_len = 1;
                return if (until_close) error.SyntaxError else out.items;
            }
            if (self.src[self.pos] == ']') {
                self.err_off = @intCast(self.pos);
                self.err_len = 1;
                if (!until_close) return error.SyntaxError;
                self.pos += 1;
                return out.items;
            }
            try out.append(self.alloc, try self.parseOne());
        }
    }
    fn parseOne(self: *Parser) CompileError!Node {
        const s = self.pos;
        const c = self.src[s];
        if (c == '[') {
            if (self.depth >= MAX_COMPILE_DEPTH) {
                self.err_off = @intCast(s);
                return error.SyntaxError;
            }
            self.pos += 1;
            self.depth += 1;
            const items = try self.parseList(true);
            self.depth -= 1;
            return .{ .kind = .list, .items = items, .off = @intCast(s), .len = 1 };
        }
        if (c == '"') {
            self.pos += 1;
            while (self.pos < self.src.len and self.src[self.pos] != '"') : (self.pos += 1) if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 1;
            };
            if (self.pos < self.src.len) self.pos += 1;
            return .{ .kind = .str, .text = self.src[s..self.pos], .off = @intCast(s), .len = @intCast(@min(self.pos - s, 160)) };
        }
        if (c == '`') {
            var nq: usize = 0;
            while (self.pos < self.src.len and self.src[self.pos] == '`') : (nq += 1) self.pos += 1;
            var run: usize = 0;
            while (self.pos < self.src.len) : (self.pos += 1) {
                run = if (self.src[self.pos] == '`') run + 1 else 0;
                if (run == nq) {
                    self.pos += 1;
                    break;
                }
            }
            return .{ .kind = .raw, .text = self.src[s..self.pos], .off = @intCast(s), .len = @intCast(@min(self.pos - s, 160)) };
        }
        while (self.pos < self.src.len and std.mem.indexOfScalar(u8, " \t\r\n[]#\"`", self.src[self.pos]) == null) self.pos += 1;
        const txt = self.src[s..self.pos];
        const tlen: u16 = @intCast(@min(txt.len, 160));
        if (txt[0] == ':') return .{ .kind = .sym, .text = txt[1..], .off = @intCast(s), .len = tlen };
        const d0 = if (txt[0] == '-' and txt.len > 1) txt[1] else txt[0];
        const kind: NodeKind = if (d0 >= '0' and d0 <= '9') (if (std.mem.indexOfAny(u8, txt, ".eE") != null and !(txt.len > 2 and txt[0] == '0' and (txt[1] == 'x' or txt[1] == 'X'))) .flt else .int) else .ident;
        return .{ .kind = kind, .text = txt, .off = @intCast(s), .len = tlen };
    }
};

pub fn readTextLit(alloc: std.mem.Allocator, n: Node) CompileError![]const u8 {
    if (n.kind == .raw) {
        var nq: usize = 0;
        while (nq < n.text.len and n.text[nq] == '`') : (nq += 1) {}
        if (nq == 0 or n.text.len < nq * 2) return error.SyntaxError;
        for (n.text[n.text.len - nq ..]) |ch| if (ch != '`') return error.SyntaxError;
        const inner = std.mem.trim(u8, n.text[nq .. n.text.len - nq], " \t\r\n");
        return if (std.unicode.utf8ValidateSlice(inner)) try alloc.dupe(u8, inner) else error.InvalidUtf8;
    }
    if (n.kind != .str or n.text.len < 2 or n.text[0] != '"' or n.text[n.text.len - 1] != '"') return error.SyntaxError;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i + 1 < n.text.len) : (i += 1) {
        if (n.text[i] == '\\' and i + 2 < n.text.len) {
            i += 1;
            try out.append(alloc, switch (n.text[i]) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                '\\' => '\\',
                '"' => '"',
                else => n.text[i],
            });
        } else try out.append(alloc, n.text[i]);
    }
    return if (std.unicode.utf8ValidateSlice(out.items)) out.items else error.InvalidUtf8;
}

pub fn parseLitBits(types: *const ty.Table, n: Node, target: ty.TypeId) CompileError!u64 {
    const d = types.get(target);
    if (d.kind == .float) {
        const fv = std.fmt.parseFloat(f64, n.text) catch return error.SyntaxError;
        return if (d.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(fv)))) else @bitCast(fv);
    }
    if (d.kind != .int) return error.TypeMismatch;
    return elu.packInt(d, std.fmt.parseInt(i128, n.text, 0) catch return error.SyntaxError) catch return error.InvalidType;
}
