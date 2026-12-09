comptime {
    _ = @import("scalars_and_ops.zig");
    _ = @import("control_and_tailcalls.zig");
    _ = @import("memory_and_gc.zig");
    _ = @import("graphs_and_checkpoints.zig");
    _ = @import("allowances_and_quantum.zig");
    _ = @import("isolation_and_authority.zig");
    _ = @import("host_io_and_http.zig");
    _ = @import("stdlib_and_repl.zig");
    _ = @import("fuzz_sandbox.zig");
}
