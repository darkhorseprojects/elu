# Elu Compiler and Runtime

## Pipeline
1. **Single-pass compiler (`src/compile.zig`)**: parses `.elu` source directly into native machine code through `emit.Builder` (`src/emit.zig`) without building an AST, bytecode IR, or interpreter. `compileExpr` propagates `(expected_type, tail)` downward so numeric literals adopt their target width (`i1`–`i64`, `u1`–`u64`, `f32`, `f64`), compile-time immediates fold without closure capture, and self tail-calls emit in-place loops.
2. **Type table (`src/type.zig`)**: interns all types per `Runtime` as `u32` `TypeId`s (`Kind`: `unit`, `bool`, `symbol`, `text`, `never`, `any`, `int`, `float`, `handle`, `node`, `fn_type`, `opt`), tracked against a transactional metadata quota (`MAX_META_BYTES = 4 MiB`).
3. **Unified native emitter (`src/emit.zig`, `src/native/x86_64.zig`, `src/native/aarch64.zig`, `src/native/riscv64.zig`)**: emits executable x86-64 (SysV/Win64), AArch64 (AAPCS64), or RISC-V 64 (RV64GC) code directly into `CodeUnit` slabs (`vmAlloc` + `vmProtect` with strict `RW -> RX` W^X transitions).
   - Fast scalars (`i1`–`i64`, `u1`–`u64`, `f64`, `bool`, `symbol`), comparisons, branches, fixed `node` field loads/stores, `len`, self tail-calls, and returns lower directly to native instructions with register caching and soft-quantum fuel checks at every branch, back-edge, call, return, and runtime op.
   - Heap allocations, dynamic calls, SIMD (`vector`), `cast`, `spawn`/`step`, and `view`/`restore` invoke `Machine.rtOp` (`src/ops.zig`) using compact 8-byte packed `ops.Hdr` descriptors (`Tag` + slot indices) and per-yield-point `init_slots` masks so suspended frames never expose uninitialized slots.

## Memory Layout (`src/heap.zig`, `src/type.zig`)
Every heap object begins with a 16-byte `ObjHeader { ty: u32, length: u32, extent: u32, scratch: u32 }` inside a machine-owned virtual-memory `Arena`:
- **Bit-packed dynamic arrays (`[vec T]`, `text`)**: `(length * bitWidth(T) + 7) / 8` bytes. Byte-aligned widths (`8/16/32/64` bits) use direct loads/stores; sub-byte/arbitrary widths (`1`–`63` bits) use bit-offset shift/mask access.
- **Slot objects (`[*]u64`)**: fixed positional/named `[node ...]` (`slots[i]`), boxed `any` (`hdr.length = inner_ty`, `slots[0] = value`), boxed scalar `?T` (`slots[0] = value`), and closures (`hdr.length = cap_count`, `slots[0] = *emit.Fn`, `slots[1..] = captures`).

## GC, Isolation, Checkpoints & Embedding (`src/heap.zig`, `src/machine.zig`, `src/graph.zig`, `src/c_api.zig`)
- Each `Machine` owns an isolated `Arena`, hard fuel/byte `Allowance`, soft-quantum scheduler state, and capability `grants` bitmask.
- `TypeTable.forEachRef` drives both mark-compact GC (`Arena.collect`) and unified `ELUG` v8 serialization (`graph.view` / `graph.restore` for values and paused child machines).
- `[spawn]` deducts and monotonically attenuates parent fuel and memory with `0` ambient grants (refunding unused budgets on teardown). Host authorities are checked at both compile time and runtime.
- `src/c_api.zig` + `include/elu.h` expose the C99 embedding API (`libelu_core`), covering runtime lifecycle, compilation, custom host authority registration, cooperative stepping, text helpers, stack traces, and `ELUG` v8 checkpoints.
