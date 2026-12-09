const std = @import("std");
const h = @import("harness.zig");
const testing = h.testing;

test "control: if, when, cond, case, optionals" {
    try testing.expectEqual(@as(i64, 10), try h.evalI64("[if true 10 20]"));
    try testing.expectEqual(@as(i64, 20), try h.evalI64("[if false 10 20]"));
    try testing.expectEqual(@as(i64, 7), try h.evalI64(
        \\[let f [lambda [x ?i64] [if [let v x] [+ v 2] 0] i64]]
        \\[f 5]
    ));
    try testing.expectEqual(@as(i64, 0), try h.evalI64(
        \\[let f [lambda [x ?i64] [if [let v x] [+ v 2] 0] i64]]
        \\[f nil]
    ));
    try testing.expectEqual(@as(i64, 3), try h.evalI64(
        \\[case :b [:a 1] [:b 3] [else 9]]
    ));
    try testing.expectEqual(@as(i64, 2), try h.evalI64(
        \\[cond [[< 5 3] 1] [[= 4 4] 2] [else 3]]
    ));
}

test "tailcalls: self recursion runs O(1) stack for 100k iterations" {
    try testing.expectEqual(@as(i64, 5000050000), try h.evalI64(
        \\[let sum [lambda [n i64 acc i64] [if [= n 0] acc [sum [- n 1] [+ acc n]]] i64]]
        \\[sum 100000 0]
    ));
}

test "tailcalls: mutual recursion via closures and root tail calls" {
    // Deep mutual tail calls exceeding MAX_FRAME_DEPTH (1024)
    try testing.expectEqual(@as(i64, 1), try h.evalI64(
        \\[let odd [lambda [n i64 f [fn [i64] i64]] [if [= n 0] 0 [f [- n 1]]] i64]]
        \\[let even [lambda [n i64] [if [= n 0] 1 [odd [- n 1] even]] i64]]
        \\[even 2000]
    ));
}

test "closures: nested capture and higher-order composition" {
    try testing.expectEqual(@as(i64, 25), try h.evalI64(
        \\[let make [lambda [k i64] [lambda [x i64] [+ x k] i64] [fn [i64] i64]]]
        \\[let add10 [make 10]]
        \\[add10 15]
    ));
}
