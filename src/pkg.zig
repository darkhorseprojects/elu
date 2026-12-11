const std = @import("std");
const builtin = @import("builtin");
const elu = @import("elu");
const c_api = @import("c_api");
const host = @import("host.zig");
const ty = elu.ty;
const Pool = elu.Pool;

const SANDBOX_BUDGET: elu.Allowance = .{ .fuel = 2_000_000, .bytes = 4 * 1024 * 1024 };

pub const Dep = struct { name: []const u8, git: ?[]const u8 = null, rev: ?[]const u8 = null, path: ?[]const u8 = null };
pub const Manifest = struct { name: []const u8 = "", version: []const u8 = "0.1.0", entry: []const u8 = "src/main.elu", build: ?[]const u8 = null, ext: ?[]const u8 = null, deps: []const Dep = &.{} };

fn fieldStr(rt: *const elu.Runtime, alloc: std.mem.Allocator, ptr: u64, nty: ty.TypeId, key: []const u8) !?[]const u8 {
    const fi = rt.types.fieldIndex(nty, key) orelse return null;
    if (rt.types.get(nty).fields[fi].ty != ty.BYTES) return null;
    const raw = Pool.slots(ptr)[fi];
    return if (raw != 0 and Pool.isLive(raw)) try alloc.dupe(u8, Pool.bytes(raw)) else null;
}

pub fn loadManifest(rt: *elu.Runtime, hc: *host.HostCtx, alloc: std.mem.Allocator, dir: []const u8) !Manifest {
    const src = try std.Io.Dir.cwd().readFileAlloc(hc.io, try joinPath(alloc, dir, "pkg.elu"), alloc, .limited(host.MAX_SRC_BYTES));
    const m = try rt.spawn(src, .{ .compile = .{ .grants = 0, .origin = "pkg.elu" }, .allowance = SANDBOX_BUDGET });
    defer m.close();
    const res = try host.runMachine(m, SANDBOX_BUDGET.fuel);
    if (res != .done or !rt.types.isRecord(res.done.ty) or res.done.bits == 0 or !Pool.isLive(res.done.bits)) return error.InvalidManifest;
    const v = res.done;
    var man: Manifest = .{
        .name = (try fieldStr(rt, alloc, v.bits, v.ty, "name")) orelse "",
        .version = (try fieldStr(rt, alloc, v.bits, v.ty, "version")) orelse "0.1.0",
        .entry = (try fieldStr(rt, alloc, v.bits, v.ty, "entry")) orelse "src/main.elu",
        .build = try fieldStr(rt, alloc, v.bits, v.ty, "build"),
        .ext = try fieldStr(rt, alloc, v.bits, v.ty, "ext"),
    };
    if (rt.types.fieldIndex(v.ty, "deps")) |dfi| {
        const dty = rt.types.get(v.ty).fields[dfi].ty;
        const dptr = Pool.slots(v.bits)[dfi];
        if (rt.types.isRecord(dty) and dptr != 0 and Pool.isLive(dptr)) {
            var deps: std.ArrayList(Dep) = .empty;
            for (rt.types.get(dty).fields, 0..) |df, i| {
                const ep = Pool.slots(dptr)[i];
                if (df.name.len == 0 or !rt.types.isRecord(df.ty) or ep == 0 or !Pool.isLive(ep)) continue;
                try deps.append(alloc, .{
                    .name = try alloc.dupe(u8, df.name),
                    .git = try fieldStr(rt, alloc, ep, df.ty, "git"),
                    .rev = try fieldStr(rt, alloc, ep, df.ty, "rev"),
                    .path = try fieldStr(rt, alloc, ep, df.ty, "path"),
                });
            }
            man.deps = deps.items;
        }
    }
    return man;
}

pub fn joinPath(alloc: std.mem.Allocator, a: []const u8, b: []const u8) ![]u8 {
    if (b.len > 0 and (b[0] == '/' or (b.len > 1 and b[1] == ':'))) return alloc.dupe(u8, b);
    return if (a.len == 0 or std.mem.eql(u8, a, ".")) alloc.dupe(u8, b) else std.fs.path.join(alloc, &.{ a, b });
}

fn findManifestDir(io: std.Io, alloc: std.mem.Allocator, origin: []const u8) ?[]u8 {
    const cwd = std.Io.Dir.cwd();
    var cur: []u8 = alloc.dupe(u8, if (origin.len == 0 or origin[0] == '<') "." else (std.fs.path.dirname(origin) orelse ".")) catch return null;
    for (0..16) |_| {
        if (cwd.statFile(io, joinPath(alloc, cur, "pkg.elu") catch return null, .{})) |_| return cur else |_| {}
        if (std.mem.eql(u8, cur, "/")) return null;
        const next = if (std.mem.eql(u8, cur, ".")) (std.fs.path.dirname(cwd.realPathFileAlloc(io, ".", alloc) catch return null) orelse return null) else (std.fs.path.dirname(cur) orelse ".");
        if (std.mem.eql(u8, next, cur)) return null;
        cur = alloc.dupe(u8, next) catch return null;
    }
    return null;
}

fn cacheDir(hc: *const host.HostCtx, alloc: std.mem.Allocator) ![]u8 {
    if (try hc.getEnv(alloc, "ELU_CACHE")) |v| {
        if (v.len > 0) return v;
        alloc.free(v);
    }
    if (builtin.os.tag == .windows) {
        if (try hc.getEnv(alloc, "LOCALAPPDATA")) |v| {
            defer alloc.free(v);
            if (v.len > 0) return std.fs.path.join(alloc, &.{ v, "elu" });
        }
    } else {
        if (try hc.getEnv(alloc, "XDG_CACHE_HOME")) |v| {
            defer alloc.free(v);
            if (v.len > 0) return std.fs.path.join(alloc, &.{ v, "elu" });
        }
        if (try hc.getEnv(alloc, "HOME")) |v| {
            defer alloc.free(v);
            if (v.len > 0) return std.fs.path.join(alloc, &.{ v, ".cache", "elu" });
        }
    }
    return alloc.dupe(u8, ".elu-cache");
}

fn runCmd(io: std.Io, argv: []const []const u8, cwd_path: ?[]const u8) !void {
    var ch = try std.process.spawn(io, .{ .argv = argv, .cwd = if (cwd_path) |p| .{ .path = p } else .inherit, .stdin = .ignore, .stdout = .ignore, .stderr = .inherit });
    switch (try ch.wait(io)) {
        .exited => |code| if (code != 0) return error.CommandFailed,
        else => return error.CommandFailed,
    }
}

fn ensureFetched(hc: *const host.HostCtx, alloc: std.mem.Allocator, git_url: []const u8, rev: []const u8) ![]u8 {
    if (rev.len < 7 or rev.len > 64) return error.InvalidRev;
    for (rev) |c| if (!std.ascii.isHex(c)) return error.InvalidRev;
    const pdir = try std.fs.path.join(alloc, &.{ try cacheDir(hc, alloc), "p" });
    const dst = try std.fs.path.join(alloc, &.{ pdir, rev });
    const cwd = std.Io.Dir.cwd();
    if (cwd.openDir(hc.io, dst, .{})) |d| {
        var dir = d;
        dir.close(hc.io);
        return dst;
    } else |_| {}
    try cwd.createDirPath(hc.io, pdir);
    const tmp = try std.fmt.allocPrint(alloc, "{s}.tmp-{d}", .{ dst, std.Io.Clock.awake.now(hc.io).nanoseconds });
    try cwd.createDirPath(hc.io, tmp);
    errdefer cwd.deleteTree(hc.io, tmp) catch {};
    try runCmd(hc.io, &.{ "git", "init", "-q" }, tmp);
    try runCmd(hc.io, &.{ "git", "remote", "add", "--", "origin", git_url }, tmp);
    runCmd(hc.io, &.{ "git", "fetch", "-q", "--depth", "1", "origin", rev }, tmp) catch try runCmd(hc.io, &.{ "git", "fetch", "-q", "origin" }, tmp);
    try runCmd(hc.io, &.{ "git", "checkout", "-q", rev }, tmp);
    std.Io.Dir.rename(cwd, tmp, cwd, dst, hc.io) catch {
        if (cwd.openDir(hc.io, dst, .{})) |d| {
            var dir = d;
            dir.close(hc.io);
            cwd.deleteTree(hc.io, tmp) catch {};
            return dst;
        } else |_| return error.FetchFailed;
    };
    return dst;
}

fn ensureExtBuilt(hc: *const host.HostCtx, alloc: std.mem.Allocator, pkg_dir: []const u8, man: Manifest) !?[]u8 {
    const stem = man.ext orelse return null;
    const lib = if (std.mem.endsWith(u8, stem, ".so") or std.mem.endsWith(u8, stem, ".dylib") or std.mem.endsWith(u8, stem, ".dll"))
        try joinPath(alloc, pkg_dir, stem)
    else blk: {
        const fname = switch (builtin.os.tag) {
            .macos => try std.fmt.allocPrint(alloc, "lib{s}.dylib", .{std.fs.path.basename(stem)}),
            .windows => try std.fmt.allocPrint(alloc, "{s}.dll", .{std.fs.path.basename(stem)}),
            else => try std.fmt.allocPrint(alloc, "lib{s}.so", .{std.fs.path.basename(stem)}),
        };
        break :blk try joinPath(alloc, pkg_dir, if (std.fs.path.dirname(stem)) |sd| try std.fs.path.join(alloc, &.{ sd, fname }) else fname);
    };
    if (std.Io.Dir.cwd().statFile(hc.io, lib, .{})) |_| return lib else |_| {}
    const bcmd = man.build orelse return error.MissingExtension;
    try runCmd(hc.io, if (builtin.os.tag == .windows) &.{ "cmd", "/C", bcmd } else &.{ "/bin/sh", "-c", bcmd }, pkg_dir);
    _ = try std.Io.Dir.cwd().statFile(hc.io, lib, .{});
    return lib;
}

fn resolveDepDir(hc: *const host.HostCtx, alloc: std.mem.Allocator, manifest_dir: []const u8, dep: Dep) ![]u8 {
    if (dep.path) |p| return joinPath(alloc, manifest_dir, p);
    if (dep.git) |g| if (dep.rev) |r| return ensureFetched(hc, alloc, g, r);
    return error.InvalidDep;
}

pub fn resolvePkg(rt: *elu.Runtime, hc: *host.HostCtx, caller_origin: []const u8, name: []const u8, alloc: std.mem.Allocator) ?elu.SourceRes {
    const mdir = findManifestDir(hc.io, alloc, caller_origin) orelse return null;
    const man = loadManifest(rt, hc, alloc, mdir) catch return null;
    const dep = for (man.deps) |d| {
        if (std.mem.eql(u8, d.name, name)) break d;
    } else return null;
    const dep_dir = resolveDepDir(hc, alloc, mdir, dep) catch return null;
    var entry_rel: []const u8 = std.fmt.allocPrint(alloc, "{s}.elu", .{name}) catch return null;
    if (loadManifest(rt, hc, alloc, dep_dir)) |dman| {
        if (dman.entry.len > 0) entry_rel = dman.entry;
        if (ensureExtBuilt(hc, alloc, dep_dir, dman) catch return null) |lib| {
            const canon = std.Io.Dir.cwd().realPathFileAlloc(hc.io, lib, alloc) catch lib;
            const loaded = for (hc.loaded_exts.items) |prev| {
                if (std.mem.eql(u8, prev, canon)) break true;
            } else false;
            if (!loaded) {
                c_api.loadExtension(rt, canon) catch return null;
                hc.loaded_exts.ensureUnusedCapacity(hc.gpa, 1) catch return null;
                hc.loaded_exts.appendAssumeCapacity(hc.gpa.dupe(u8, canon) catch return null);
            }
        }
    } else |_| {}
    const entry_path = joinPath(alloc, dep_dir, entry_rel) catch return null;
    return .{ .src = std.Io.Dir.cwd().readFileAlloc(hc.io, entry_path, alloc, .limited(host.MAX_SRC_BYTES)) catch return null, .origin = entry_path };
}

fn writeManifest(io: std.Io, alloc: std.mem.Allocator, man: Manifest) !void {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(alloc, ":name    \"{s}\"\n:version \"{s}\"\n:entry   \"{s}\"\n", .{ man.name, man.version, man.entry });
    if (man.build) |b| try buf.print(alloc, ":build   \"{s}\"\n", .{b});
    if (man.ext) |e| try buf.print(alloc, ":ext     \"{s}\"\n", .{e});
    try buf.appendSlice(alloc, if (man.deps.len == 0) ":deps    [node]\n" else ":deps    [node\n");
    for (man.deps) |d| {
        try buf.print(alloc, "  :{s} [node", .{d.name});
        if (d.git) |g| try buf.print(alloc, " :git \"{s}\"", .{g});
        if (d.rev) |r| try buf.print(alloc, " :rev \"{s}\"", .{r});
        if (d.path) |p| try buf.print(alloc, " :path \"{s}\"", .{p});
        try buf.appendSlice(alloc, "]\n");
    }
    if (man.deps.len > 0) try buf.appendSlice(alloc, "]\n");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "pkg.elu", .data = buf.items });
}

pub fn cmdInit(io: std.Io, alloc: std.mem.Allocator, name_opt: ?[]const u8, w: *std.Io.Writer) !void {
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(io, "pkg.elu", .{})) |_| {
        try w.writeAll("elu init: pkg.elu already exists\n");
        return error.AlreadyExists;
    } else |_| {}
    const name = name_opt orelse std.fs.path.basename(cwd.realPathFileAlloc(io, ".", alloc) catch "app");
    try writeManifest(io, alloc, .{ .name = name });
    if (cwd.statFile(io, "src/main.elu", .{})) |_| {} else |_| {
        try cwd.createDirPath(io, "src");
        try cwd.writeFile(io, .{ .sub_path = "src/main.elu", .data = "[let [:write] [import :host :sys]]\n[write \"hello from elu\\n\"]\n" });
    }
    try w.print("elu init: created pkg.elu ({s})\n", .{name});
}

fn fetchRec(rt: *elu.Runtime, hc: *host.HostCtx, alloc: std.mem.Allocator, dir: []const u8, seen: *std.StringHashMapUnmanaged(void), count: *usize, w: *std.Io.Writer) !void {
    const canon = std.Io.Dir.cwd().realPathFileAlloc(hc.io, dir, alloc) catch dir;
    if ((try seen.getOrPut(alloc, canon)).found_existing) return;
    const man = loadManifest(rt, hc, alloc, dir) catch return;
    for (man.deps) |dep| {
        const dep_dir = try resolveDepDir(hc, alloc, dir, dep);
        count.* += 1;
        try w.print("  {s} -> {s}\n", .{ dep.name, dep_dir });
        if (loadManifest(rt, hc, alloc, dep_dir)) |dman| {
            if (try ensureExtBuilt(hc, alloc, dep_dir, dman)) |lib| try w.print("  built {s}\n", .{lib});
            try fetchRec(rt, hc, alloc, dep_dir, seen, count, w);
        } else |_| {}
    }
}

pub fn cmdFetch(rt: *elu.Runtime, hc: *host.HostCtx, alloc: std.mem.Allocator, w: *std.Io.Writer) !void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var count: usize = 0;
    try fetchRec(rt, hc, alloc, ".", &seen, &count, w);
    try w.print("elu fetch: ok ({d} deps)\n", .{count});
}

pub fn cmdAdd(rt: *elu.Runtime, hc: *host.HostCtx, alloc: std.mem.Allocator, args: []const []const u8, w: *std.Io.Writer) !void {
    if (args.len < 2) {
        try w.writeAll("usage: elu add <name> <git-url|path> [--rev <sha>]\n");
        return error.InvalidArgs;
    }
    const name = args[0];
    const explicit_path = args.len >= 3 and std.mem.eql(u8, args[1], "--path");
    const target = if (explicit_path) args[2] else args[1];
    const rev_opt: ?[]const u8 = if (!explicit_path and args.len >= 4 and std.mem.eql(u8, args[2], "--rev")) args[3] else null;
    const is_git = !explicit_path and (rev_opt != null or std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://") or std.mem.startsWith(u8, target, "git@") or std.mem.startsWith(u8, target, "ssh://") or std.mem.startsWith(u8, target, "file://") or std.mem.endsWith(u8, target, ".git"));
    const rev: ?[]const u8 = if (!is_git) null else (rev_opt orelse blk: {
        const res = try std.process.run(alloc, hc.io, .{ .argv = &.{ "git", "ls-remote", "--", target, "HEAD" } });
        switch (res.term) {
            .exited => |c| if (c != 0) return error.CommandFailed,
            else => return error.CommandFailed,
        }
        const end = std.mem.indexOfAny(u8, res.stdout, " \t\r\n") orelse return error.InvalidRev;
        if (end < 7) return error.InvalidRev;
        break :blk res.stdout[0..end];
    });
    const man = loadManifest(rt, hc, alloc, ".") catch Manifest{ .name = "app" };
    var new_deps: std.ArrayList(Dep) = .empty;
    var replaced = false;
    const nd: Dep = if (is_git) .{ .name = name, .git = target, .rev = rev } else .{ .name = name, .path = target };
    for (man.deps) |d| {
        if (std.mem.eql(u8, d.name, name)) {
            try new_deps.append(alloc, nd);
            replaced = true;
        } else try new_deps.append(alloc, d);
    }
    if (!replaced) try new_deps.append(alloc, nd);
    var updated = man;
    updated.deps = new_deps.items;
    try writeManifest(hc.io, alloc, updated);
    try w.print("elu add: {s} -> {s}\n", .{ name, rev orelse target });
    if (is_git) _ = try ensureFetched(hc, alloc, target, rev.?);
}
