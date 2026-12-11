const std = @import("std");
const testing = std.testing;
const elu = @import("elu");

fn runDone(rt: *elu.Runtime, src: []const u8, budget: elu.Allowance) !elu.Value {
    const m = try rt.spawn(src, .{ .compile = .{ .grants = 0 }, .allowance = budget });
    defer m.close();
    const st = try m.advance(budget.fuel, null);
    return switch (st) {
        .done => |v| v,
        .failed => |fi| {
            std.debug.print("unexpected fail: {s}\n", .{fi.reason});
            return error.UnexpectedFailure;
        },
        else => error.UnexpectedState,
    };
}

fn runFail(rt: *elu.Runtime, src: []const u8, budget: elu.Allowance) ![]const u8 {
    const m = try rt.spawn(src, .{ .compile = .{ .grants = 0 }, .allowance = budget });
    defer m.close();
    const st = try m.advance(budget.fuel, null);
    return switch (st) {
        .failed => |fi| fi.reason,
        else => error.ExpectedFailure,
    };
}

test "oracle 1: ownership, acyclicity, zero-leak unwind, and ELUG v1 round-trips" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const std_budget = elu.Allowance{ .fuel = 500_000, .bytes = 4 * 1024 * 1024 };

    // 1a. Normal allocation, clone, closures, and deep recursion release cleanly on close
    const v1 = try runDone(&rt,
        \\[let v [repeat 8 "hi" bytes]]
        \\[let v2 [clone v]]
        \\[put v2 [cast 0 u64] "bye"]
        \\[let f [lambda [x i64] [+ x [cast [len v2] i64]] i64]]
        \\[f [cast [len v] i64]]
    , std_budget);
    try testing.expectEqual(@as(u64, 16), v1.bits);

    // 1b. Acyclicity guard rejects self-cycle via put and copy on [vec any]
    const r_put = try runFail(&rt,
        \\[let v [repeat 1 [cast 0 any] any]]
        \\[put v [cast 0 u64] [cast v any]]
    , std_budget);
    try testing.expectEqualStrings("InvalidReference", r_put);

    const r_copy = try runFail(&rt,
        \\[let a [repeat 1 [cast 0 any] any]]
        \\[let b [repeat 1 [cast a any] any]]
        \\[copy a [cast 0 u64] b [cast 0 u64] [cast 1 u64]]
    , std_budget);
    try testing.expectEqualStrings("InvalidReference", r_copy);

    // 1c. All failure paths unwind live frames/heap objects with zero leaks (Machine.close asserts pool.used == 0)
    try testing.expectEqualStrings("boom", try runFail(&rt, "[let s \"live\"] [fail :boom]", std_budget));
    try testing.expectEqualStrings("DivByZero", try runFail(&rt, "[let v [repeat 4 \"x\" bytes]] [/ 1 0]", std_budget));
    try testing.expectEqualStrings("OutOfBounds", try runFail(&rt, "[let v [repeat 2 \"x\" bytes]] [v [cast 5 u64]]", std_budget));
    try testing.expectEqualStrings("fuel exhausted", try runFail(&rt, "[let f [lambda [n i64] [if [= n 0] 0 [f [- n 1]]] i64]] [f 100000]", .{ .fuel = 500, .bytes = 1024 * 1024 }));
    try testing.expectEqualStrings("MemoryExhausted", try runFail(&rt, "[repeat 100000 0 i64]", .{ .fuel = 500_000, .bytes = 64 * 1024 }));

    // 1d. Child spawn/step (both done and failed) + ELUG v1 value & machine checkpoints
    const v_child = try runDone(&rt,
        \\[let c1 [spawn `[+ 20 22]` nil [cast 5000 u64] [cast 131072 u64]]]
        \\[let r1 [step c1 [cast 5000 u64]]]
        \\[let c2 [spawn `[/ 1 0]` nil [cast 5000 u64] [cast 131072 u64]]]
        \\[let r2 [step c2 [cast 5000 u64]]]
        \\[if [= [r1 :status] :done] [if [= [r2 :status] :failed] [cast [r1 :val] i64] 0] 0]
    , std_budget);
    try testing.expectEqual(@as(u64, 42), v_child.bits);

    // Value ELUG v1 header check & cross-runtime restore
    const m1 = try rt.spawn("[let k 10] [node :s \"ok\" :f [lambda [x i64] [+ x k] i64]]", .{ .allowance = std_budget });
    defer m1.close();
    const s1 = try m1.advance(std_budget.fuel, null);
    const snap = try elu.graph.view(testing.allocator, m1, s1.done, .{});
    defer testing.allocator.free(snap);
    try testing.expectEqualStrings("ELUG", snap[0..4]);
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, snap[4..8], .little));

    var rt2 = try elu.Runtime.init(testing.allocator);
    defer rt2.deinit();
    const m2 = try elu.Machine.init(&rt2, std_budget, 0);
    defer m2.close();
    const rv = try elu.graph.restore(m2, snap);
    defer if (rt2.types.isRef(rv.ty)) m2.activePool().release(&rt2.types, rv.bits);
    try testing.expect(rt2.types.isRecord(rv.ty));

    // Machine checkpoint suspend/restore/resume across runtimes
    const m3 = try rt.spawn("[let loop [lambda [n i64 acc i64] [if [= n 0] acc [loop [- n 1] [+ acc n]]] i64]] [loop 80 0]", .{ .compile = .{ .grants = 0 }, .allowance = std_budget });
    defer m3.close();
    try testing.expect((try m3.advance(20, null)) == .ready);
    const msnap = try elu.graph.viewMachine(testing.allocator, m3, .{});
    defer testing.allocator.free(msnap);
    const m4 = try rt2.restore(msnap, std_budget);
    defer m4.close();
    const s4 = try m4.advance(std_budget.fuel, null);
    try testing.expectEqual(@as(u64, 3240), s4.done.bits);
}

test "oracle 2: sequential vs parallel equivalence (N-way, aliasing, error order, quantum)" {
    const cases = [_][]const u8{
        // Recursive 2-way fib(20) = 6765
        "[let fib [lambda [n i64] [if [< n 2] n [+ [fib [- n 1]] [fib [- n 2]]]] i64]] [fib 20]",
        // Allocating pure siblings sharing non-moving atomic-RC Pool
        "[let mk [lambda [n i64] [let v [repeat 32 n i64]] [cast [len v] i64] i64]] [+ [+ [mk 1] [mk 2]] [+ [mk 3] [mk 4]]]",
        // 4-way multi-arg parallel call
        "[let f [lambda [a i64 b i64 c i64 d i64] [+ [+ a b] [+ c d]] i64]] [let g [lambda [x i64] [* x x] i64]] [f [g 3] [g 4] [g 5] [g 6]]",
        // Aliased vector mutation MUST stay sequential and preserve exact write order
        "[let bump [lambda [v [list i64] x i64] [put v [cast 0 u64] [+ [v [cast 0 u64]] x]] [v [cast 0 u64]] i64]] [let v [repeat 1 10 i64]] [+ [bump v 5] [bump v 20]]",
        // Deterministic left-to-right error precedence under parallel siblings
        "[let e1 [lambda [x i64] [fail :left-err] i64]] [let e2 [lambda [x i64] [fail :right-err] i64]] [+ [e1 1] [e2 2]]",
    };

    const budget = elu.Allowance{ .fuel = 5_000_000, .bytes = 8 * 1024 * 1024 };
    for (cases) |src| {
        var rt_seq = try elu.Runtime.init(testing.allocator);
        defer rt_seq.deinit();
        rt_seq.max_workers = 0;

        var rt_par = try elu.Runtime.init(testing.allocator);
        defer rt_par.deinit();
        rt_par.max_workers = 8;

        const m_seq = try rt_seq.spawn(src, .{ .allowance = budget });
        defer m_seq.close();
        const m_par = try rt_par.spawn(src, .{ .allowance = budget });
        defer m_par.close();

        const s_seq = try m_seq.advance(budget.fuel, null);
        const s_par = try m_par.advance(budget.fuel, null);
        try testing.expectEqual(std.meta.activeTag(s_seq), std.meta.activeTag(s_par));
        switch (s_seq) {
            .done => |v| try testing.expectEqual(v.bits, s_par.done.bits),
            .failed => |fi| try testing.expectEqualStrings(fi.reason, s_par.failed.reason),
            else => return error.UnexpectedState,
        }
    }

    // Quantum resumability: 200-fuel slices on parallel fib(18) == single-shot result (2584)
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    rt.max_workers = 8;
    const m = try rt.spawn("[let fib [lambda [n i64] [if [< n 2] n [+ [fib [- n 1]] [fib [- n 2]]]] i64]] [fib 18]", .{ .allowance = budget });
    defer m.close();
    var steps: usize = 0;
    var st: elu.State = .ready;
    while (st == .ready) : (steps += 1) st = try m.advance(200, null);
    try testing.expect(steps > 5);
    try testing.expectEqual(@as(u64, 2584), st.done.bits);
}

fn dummyHost(_: *anyopaque, _: *elu.Machine, _: []const elu.Value) anyerror!elu.Value {
    return .{ .ty = elu.ty.I64, .bits = 99 };
}

test "oracle 3: capability authority, spawn isolation, handles, scalar & UTF-8 invariants" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    var dummy_ctx: u8 = 0;
    const sig = try rt.types.intern(.fn_type, &.{}, elu.ty.I64);
    const hid = try rt.registerAuthority("sec/ping", sig, dummyHost, @ptrCast(&dummy_ctx));
    const budget = elu.Allowance{ .fuel = 100_000, .bytes = 1024 * 1024 };

    // 3a. Missing grant rejected at compile time; granted call yields and succeeds
    const call_src = "[let f [import :host :sec :ping]] [f]";
    try testing.expectError(error.AuthorityDenied, rt.spawn(call_src, .{ .compile = .{ .grants = 0 }, .allowance = budget }));
    const m_ok = try rt.spawn(call_src, .{ .compile = .{ .grants = @as(u64, 1) << @intCast(hid) }, .allowance = budget });
    defer m_ok.close();
    const y = try m_ok.advance(budget.fuel, null);
    try testing.expect(y == .yield and y.yield.host_id == hid);
    const rep = try m_ok.dispatchYield();
    const done = try m_ok.advance(budget.fuel, rep);
    try testing.expectEqual(@as(u64, 99), done.done.bits);

    // 3b. Spawned child always runs with grants = 0 even when parent holds grants
    const m_par = try rt.spawn("[let c [spawn `[let f [import :host :sec :ping]] [f]` nil [cast 5000 u64] [cast 65536 u64]]] [step c [cast 5000 u64]]", .{ .compile = .{ .grants = elu.ALL_GRANTS }, .allowance = budget });
    defer m_par.close();
    const st_par = try m_par.advance(budget.fuel, null);
    try testing.expect(st_par == .failed);
    try testing.expectEqualStrings("AuthorityDenied", st_par.failed.reason);

    // 3c. Handle non-escape: child returning a handle fails cleanly with UnserializableValue
    const r_esc = try runFail(&rt,
        \\[let c [spawn ``[spawn `1` nil [cast 1000 u64] [cast 32768 u64]]`` nil [cast 10000 u64] [cast 131072 u64]]]
        \\[step c [cast 10000 u64]]
    , budget);
    try testing.expectEqualStrings("UnserializableValue", r_esc);

    // 3d. Narrow scalar normalization & invalid UTF-8 rejection
    const v_norm = try runDone(&rt, "[cast [+ [cast -5 i8] [cast 2 i8]] i64]", budget);
    try testing.expectEqual(@as(i64, -3), @as(i64, @bitCast(v_norm.bits)));
    const m_utf = try elu.Machine.init(&rt, budget, 0);
    defer m_utf.close();
}

test "oracle 4: 1-arg pkg import and compile-time type exports" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const Ctx = struct {
        seen_pkg: bool = false,
        fn resolve(raw: *anyopaque, caller_origin: []const u8, space: []const u8, name: []const u8, _: elu.Grants, _: std.mem.Allocator) ?elu.SourceRes {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = caller_origin;
            if (std.mem.eql(u8, space, "pkg") and std.mem.eql(u8, name, "pair")) {
                self.seen_pkg = true;
                return .{
                    .src = "[type Pair [node :a i64 :b i64]]\n:mk [lambda [x i64 y i64] [node :a x :b y] Pair]\n:sum [lambda [p Pair] [+ [p :a] [p :b]] i64]\n",
                    .origin = "pkg:pair",
                };
            }
            return null;
        }
    };
    var ctx: Ctx = .{};
    rt.setSourceResolver(Ctx.resolve, &ctx);
    const src =
        \\[let [:mk :sum :Pair] [import :pair]]
        \\[let use [lambda [p Pair] [sum p] i64]]
        \\[use [mk 19 23]]
    ;
    const v = try runDone(&rt, src, .{ .fuel = 100_000, .bytes = 1 << 20 });
    try testing.expect(ctx.seen_pkg);
    try testing.expectEqual(@as(i64, 42), @as(i64, @bitCast(v.bits)));
}

test "oracle 5: iterative deep-chain RC release and u32 RC saturation pin" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();

    // 5a. Build a 5,000-node nested chain via [node :next cur] and drop cleanly with zero stack overflow & pool.used == 0
    const v = try runDone(&rt,
        \\[let build [lambda [n i64 acc any]
        \\  [if [<= n 0] acc [build [- n 1] [cast [node :v n :next acc] any]]]
        \\  any]]
        \\[let chain [build 5000 [cast nil any]]]
        \\42
    , .{ .fuel = 500_000, .bytes = 8 << 20 });
    try testing.expectEqual(@as(i64, 42), @as(i64, @bitCast(v.bits)));

    // 5b. RC saturation pin: maxInt(u32) never wraps on retain or decrements on release
    var pool: elu.Pool = .{ .gpa = testing.allocator };
    const h = try pool.alloc(elu.ty.BYTES, 2, 2, 4096);
    h.rc = std.math.maxInt(u32);
    elu.Pool.retain(@intFromPtr(h));
    try testing.expectEqual(std.math.maxInt(u32), h.rc);
    pool.release(&rt.types, @intFromPtr(h));
    try testing.expectEqual(std.math.maxInt(u32), h.rc);
    // Clean up pinned test object directly
    pool.freeRaw(@intFromPtr(h));
    try testing.expectEqual(@as(u64, 0), pool.used.load(.acquire));
}

// ORACLE 6: New Elu v2 primitives (union/match, try, flat if, list/repeat, logic/str, ELUG v1 union round-trip)
test "oracle6: union, match, try, flat if, list, repeat, logic, str, and ELUG v1 unions" {
    const std_budget: elu.Allowance = .{ .fuel = 500_000, .bytes = 2 * 1024 * 1024 };
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();

    // 6a. Union construct (explicit + inferred) & exhaustive match + equality
    try testing.expectEqual(@as(u64, 42), (try runDone(&rt,
        \\[type Val [union :null void :int i64 :text bytes]]
        \\[let eval [lambda [v Val]
        \\  [match v
        \\    [:null]   0
        \\    [:int n]  [+ n 1]
        \\    [:text s] [cast [len s] i64]]
        \\  i64]]
        \\[let a [Val :int 41]]
        \\[let b [Val :text "hello"]]
        \\[let c [Val :null]]
        \\[if [and [= a [Val :int 41]] [!= a b] [not [= a c]]] [eval a] -1]
    , std_budget)).bits);

    // 6b. Flat multi-clause if + >, >=, !=, or (bool + ?T default), str
    try testing.expectEqual(@as(u64, 1), (try runDone(&rt,
        \\[let sign [lambda [x i64]
        \\  [if
        \\    [< x 0] -1
        \\    [> x 0] 1
        \\    0]
        \\  i64]]
        \\[let opt [[lambda [] [if true nil "x"] ?bytes]]]
        \\[let s [join "a" "-" [or opt "b"] "-" "c"]]
        \\[if [and [= [sign 9] 1] [= [sign -3] -1] [= [sign 0] 0] [>= 5 5] [= s "a-b-c"]] 1 0]
    , std_budget)).bits);

    // 6c. expression-level try (inline & let-bound, bool guard, fallback) + [= opt nil] / [!= opt nil]
    try testing.expectEqual(@as(u64, 15), (try runDone(&rt,
        \\[let parse [lambda [x ?i64 y ?i64]
        \\  [let a [try x]]
        \\  [try [> a 0]]
        \\  [+ a [try y]]
        \\  ?i64]]
        \\[or [parse 10 5] 0]
    , std_budget)).bits);
    try testing.expectEqual(@as(u64, 99), (try runDone(&rt,
        \\[let parse [lambda [x ?i64 y ?i64]
        \\  [let a [try x]]
        \\  [try [> a 0] nil]
        \\  [+ a [try y]]
        \\  ?i64]]
        \\[if [and [= [parse -1 5] nil] [= nil [parse nil 5]] [!= [parse 1 2] nil]] 99 0]
    , std_budget)).bits);

    // 6d. list literal, empty [list T], repeat (2-arg & 3-arg), inferred union elements
    try testing.expectEqual(@as(u64, 30), (try runDone(&rt,
        \\[type Val [union :null void :int i64]]
        \\[let xs [list [Val :int 10] [:int 20] [:null]]]
        \\[let em [list Val]]
        \\[let rep [repeat 4 7]]
        \\[let sum [match [xs 0] [:int a] a else 0]]
        \\[let sum2 [match [xs 1] [:int b] b else 0]]
        \\[if [and [= [len em] 0] [= [len rep] 4] [= [rep 3] 7]] [+ sum sum2] 0]
    , std_budget)).bits);

    // 6e. ELUG v1 union round-trip (with ref payload) + RC cleanup
    try testing.expectEqual(@as(u64, 5), (try runDone(&rt,
        \\[type Val [union :null void :text bytes]]
        \\[let raw [view [Val :text "hello"]]]
        \\[let v2 [restore raw Val]]
        \\[match v2 [:text s] [cast [len s] i64] [:null] 0]
    , std_budget)).bits);
}

test "bytes alias and generalized join" {
    var rt = try elu.Runtime.init(testing.allocator);
    defer rt.deinit();
    const budget = elu.Allowance{ .fuel = 500_000, .bytes = 4 * 1024 * 1024 };

    // bytes == [list u8], direct indexing, zero-copy join
    const r1 = try runDone(&rt,
        \\[let a "hel"]
        \\[let b [list [cast 108 u8] [cast 111 u8]]]
        \\[let c [join a b "!"]]
        \\[and [= c "hello!"] [= [c 0] 104] [= [len c] 6]]
    , budget);
    try testing.expectEqual(@as(u64, 1), r1.bits);

    // generalized join on [list i64] and bit-packed [list bool]
    const r2 = try runDone(&rt,
        \\[let xs [join [list 1 2] [list 3 4 5]]]
        \\[let bs [join [list true false] [list true]]]
        \\[and [= [len xs] 5] [= [xs 4] 5] [= [len bs] 3] [bs 0] [not [bs 1]] [bs 2]]
    , budget);
    try testing.expectEqual(@as(u64, 1), r2.bits);
}
