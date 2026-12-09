const std = @import("std");
const h = @import("harness.zig");
const elu = h.elu;
const ty = h.ty;
const testing = h.testing;

test "stdlib: all 16 embedded modules pass in-file tests" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var hc: h.host.HostCtx = .{ .io = threaded.io(), .gpa = testing.allocator };
    try h.host.registerAll(&rt, &hc);

    var total: u64 = 0;
    for (h.host.std_modules) |mod| {
        total += try h.host.runInFileTests(&rt, mod.src);
    }
    try testing.expect(total >= 16);
}

test "repl: persistent session preserves live mutations and stays GC-safe (#11, #12)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var calls: usize = 0;
    const bump = struct {
        fn call(p: *anyopaque, _: *elu.Machine, _: []const elu.Value) !elu.Value {
            const c: *usize = @ptrCast(@alignCast(p));
            c.* += 1;
            return .{ .ty = ty.I64, .bits = @intCast(c.*) };
        }
    }.call;
    const sig = try rt.types.intern(.fn_type, &.{}, ty.I64);
    _ = try rt.registerAuthority("test/bump", sig, bump, @ptrCast(&calls), false);

    var sess = try h.host.ReplSession.init(&rt, testing.allocator);
    defer sess.deinit();
    sess.m.stress_gc = true;

    try sess.evalLine("[let x [[import :host :test/bump]]]", null);
    try testing.expectEqual(@as(usize, 1), calls);
    try sess.evalLine("[let v [node 10]]", null);
    try sess.evalLine("[set v 0 99]", null);
    var out_buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out_buf);
    try sess.evalLine("[+ x [get v 0]]", &w);
    try testing.expectEqualStrings("100\n", w.buffered());
    try testing.expectEqual(@as(usize, 1), calls);
}

test "repl: failed binding allocation leaves schema and env_ptr consistent (#6)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var sess = try h.host.ReplSession.init(&rt, testing.allocator);
    defer sess.deinit();

    try sess.evalLine("[let a 41]", null);
    const fields_before = sess.fields.items.len;
    const env_ty_before = sess.env_ty;
    const env_ptr_before = sess.env_ptr;

    // Starve machine memory budget right before a new binding so allocObj fails
    const saved_bytes = sess.m.allowance.bytes;
    // Leave enough budget for temp_roots + eval of `99`, but push arena.cursor to committed with < PAGE spare
    // so the replacement env allocObj inside evalLine fails with MemoryExhausted!
    sess.m.arena.cursor = sess.m.arena.committed;
    sess.m.allowance.bytes = sess.m.memUsed() + 2048;
    try testing.expectError(error.MemoryExhausted, sess.evalLine("[let b 99]", null));

    // Restore budget and verify schema + prior binding are completely intact
    sess.m.allowance.bytes = saved_bytes;
    try testing.expectEqual(fields_before, sess.fields.items.len);
    try testing.expectEqual(env_ty_before, sess.env_ty);
    try testing.expectEqual(env_ptr_before, sess.env_ptr);

    var out_buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out_buf);
    try sess.evalLine("[+ a 1]", &w);
    try testing.expectEqualStrings("42\n", w.buffered());
}

test "host: concurrent runAll with built-in async ops does not mutate Runtime.types (#5)" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var hc: h.host.HostCtx = .{ .io = threaded.io(), .gpa = testing.allocator, .argv = &.{"elu"} };
    try h.host.registerAll(&rt, &hc);

    const src =
        \\[let sleep [import :host :sys/sleep]]
        \\[let ent [import :host :sys/entropy]]
        \\[let args [import :host :sys/args]]
        \\[sleep [cast 1000 u64]]
        \\[let b [ent [cast 8 u64]]]
        \\[let a [args]]
        \\[+ [len b] [len a]]
    ;
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const m1 = try rt.create(f, &.{}, .{});
    defer m1.close();
    const m2 = try rt.create(f, &.{}, .{});
    defer m2.close();
    const m3 = try rt.create(f, &.{}, .{});
    defer m3.close();

    const types_before = rt.types.descs.items.len;
    var list = [_]*elu.Machine{ m1, m2, m3 };
    try h.host.runAll(threaded.io(), testing.allocator, &list, 100_000);
    try testing.expectEqual(types_before, rt.types.descs.items.len);
    for (list) |m| try testing.expect(m.state == .done and @as(i64, @bitCast(m.state.done.bits)) == 9);
}

test "diagnostics: compiler formats expected/got types, unbound names, and source caret" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var buf: [256]u8 = undefined;

    // Type mismatch
    const src1 = "[+ 1 \"hi\"]";
    const e1 = rt.compile(src1, null, &.{});
    try testing.expectError(error.TypeMismatch, e1);
    var w1: std.Io.Writer = .fixed(&buf);
    h.host.formatCompileErr(&rt, src1, error.TypeMismatch, &w1);
    try testing.expect(std.mem.indexOf(u8, w1.buffered(), "expected i64, got text") != null);
    try testing.expect(std.mem.indexOf(u8, w1.buffered(), "^") != null);

    // Unbound identifier
    const src2 = "[+ foo 1]";
    try testing.expectError(error.UnboundIdentifier, rt.compile(src2, null, &.{}));
    var w2: std.Io.Writer = .fixed(&buf);
    h.host.formatCompileErr(&rt, src2, error.UnboundIdentifier, &w2);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "unbound 'foo'") != null);

    // Arity mismatch
    const src3 = "[let f [lambda [x i64] x i64]] [f 1 2]";
    try testing.expectError(error.ArityMismatch, rt.compile(src3, null, &.{}));
    var w3: std.Io.Writer = .fixed(&buf);
    h.host.formatCompileErr(&rt, src3, error.ArityMismatch, &w3);
    try testing.expect(std.mem.indexOf(u8, w3.buffered(), "expected 1 args") != null);
}

test "diagnostics: compile error captures origin, token span underline, and imported module line" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const bad_src = "[let x 1]\n[+ x missing_ident]";
    try testing.expectError(error.UnboundIdentifier, rt.compile(bad_src, null, &.{}));
    var out_buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out_buf);
    h.host.formatCompileErr(&rt, bad_src, error.UnboundIdentifier, &w);
    const rendered = w.buffered();
    try testing.expect(std.mem.indexOf(u8, rendered, "<main>:2:") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "^^^^^^^^^^^^^") != null);

    // Imported module error must report the imported module origin and its own line, not caller's line.
    const BadRes = struct {
        fn res(_: *anyopaque, space: []const u8, name: []const u8, _: u64, _: std.mem.Allocator) ?[]const u8 {
            if (std.mem.eql(u8, space, "mod") and std.mem.eql(u8, name, "broken")) return "[let a 1]\n[+ a bad_mod_var]";
            return null;
        }
    };
    rt.src_resolver = BadRes.res;
    rt.src_ctx = @ptrCast(&rt);
    try testing.expectError(error.UnboundIdentifier, rt.compile("[import :mod :broken]", null, &.{}));
    var out2: [512]u8 = undefined;
    var w2: std.Io.Writer = .fixed(&out2);
    h.host.formatCompileErr(&rt, "[import :mod :broken]", error.UnboundIdentifier, &w2);
    const rendered2 = w2.buffered();
    try testing.expect(std.mem.indexOf(u8, rendered2, "mod/broken:2:") != null);
    try testing.expect(std.mem.indexOf(u8, rendered2, "[+ a bad_mod_var]") != null);
    try testing.expect(std.mem.indexOf(u8, rendered2, "^^^^^^^^^^^") != null);
}

test "diagnostics: runtime failure formats Elu call stack trace" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\[let inner [lambda [x i64] [/ 10 x] i64]]
        \\[let outer [lambda [y i64] [+ 1 [inner y]] i64]]
        \\[+ 1 [outer 0]]
    ;
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{});
    defer m.close();
    const st = try m.advance(10_000, null);
    try testing.expect(st == .failed);
    var tbuf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&tbuf);
    try m.formatStackTrace(&w);
    const trace = w.buffered();
    try testing.expect(std.mem.indexOf(u8, trace, "at <main>:1 in inner") != null);
    try testing.expect(std.mem.indexOf(u8, trace, "at <main>:2 in outer") != null);
    try testing.expect(std.mem.indexOf(u8, trace, "at <main>:1 in <entry>") != null);
}

test "stdlib: base64 and json work inside 0-grant spawn and survive ELUG view/restore" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var hc: h.host.HostCtx = .{ .io = threaded.io(), .gpa = testing.allocator };
    try h.host.registerAll(&rt, &hc);

    const src =
        \\[let child `[let bytes [import :std :bytes]]
        \\[let json [import :std :json]]
        \\[let b64 [cast [[get bytes :base64/encode] [cast "elu-ok" [vec u8]]] text]]
        \\[let payload [if [let v [[get json :parse] "{\"k\":\"ZWx1LW9r\",\"n\":42}"]] v [fail :parse]]]
        \\[let k [if [let kv [[get json :get] payload "k"]] [if [let ks [[get json :as-str] kv]] ks [fail :str]] [fail :get]]]
        \\[let dec [if [let d [[get bytes :base64/decode] [cast k [vec u8]]]] [cast d text] [fail :dec]]]
        \\[let snap [view payload]]
        \\[let rest [restore snap [node :kind symbol :bool bool :num f64 :str text :arr [vec any] :obj [vec [node :key text :val any]]]]]
        \\[let n [if [let nv [[get json :get] rest "n"]] [if [let x [[get json :as-num] nv]] x [fail :num]] [fail :get2]]]
        \\[if [= b64 k] [if [= dec "elu-ok"] [= n 42.0] false] false]`]
        \\[let h [spawn child nil 2000000 4194304]]
        \\[let r [step h 2000000]]
        \\[case [get r :status] [:done [cast [get r :val] bool]] [else false]]
    ;
    const f = try rt.compile(src, null, &.{});
    defer f.unit.release();
    const m = try rt.create(f, &.{}, .{ .fuel = 5_000_000, .bytes = 8 * 1024 * 1024 });
    defer m.close();
    const st = try m.advance(5_000_000, null);
    try testing.expect(st == .done and st.done.bits == 1);
}
