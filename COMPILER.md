# Elu Compiler and Runtime

## Pipeline
1. **AST parser & single-pass compiler (`src/compile.zig`)**: parses `.elu` source into a `Node` AST and lowers it in one pass to native machine code through `emit.Builder` (`src/emit.zig`) without building a bytecode IR or interpreter. `compileExpr` propagates `(expected_type, tail)` downward so numeric literals adopt their target width (`i1`–`i64`, `u1`–`u64`, `f32`, `f64`), compile-time immediates fold without closure capture, self tail-calls emit in-place loops (`tail_prep`), and pure sibling calls (`2..8`) emit `par_group` auto-parallel dispatch.
2. **Type table (`src/type.zig`)**: interns all types per `Runtime` as `u32` `TypeId`s (`Kind`: `unit`, `bool`, `symbol`, `text`, `never`, `any`, `int`, `float`, `handle`, `node`, `fn_type`, `opt`), mutex-guarded for parallel workers and tracked against a transactional metadata quota (`MAX_META_BYTES = 4 MiB`).
3. **Unified native emitter (`src/emit.zig`, `src/native/x86_64.zig`, `src/native/aarch64.zig`, `src/native/riscv64.zig`)**: emits executable x86-64 (SysV/Win64), AArch64 (AAPCS64), or RISC-V 64 (RV64GC) code directly into `CodeUnit` slabs (`vmAlloc` + `vmProtect` with strict `RW -> RX` W^X transitions).
   - Fast scalars (`i1`–`i64`, `u1`–`u64`, `f64`, `bool`, `symbol`), comparisons, branches, fixed `node` field loads/stores, `len`, self tail-calls, and returns lower directly to native instructions with register caching and direct fuel checks at every branch, back-edge, call, return, and runtime op.
   - Heap allocations, dynamic calls, `par_group`, SIMD (`vector`), `cast`, `clone`, `spawn`/`step`, and `view`/`restore` invoke `elu.rtOp` (`src/elu.zig`) via compact 64-bit packed `OpTag` descriptors (`packOp`).

## Memory Layout (`src/mem.zig`, `src/type.zig`)
Every heap object begins with a 16-byte `ObjHeader { ty: u32, length: u32, extent: u32, rc: u32 }` allocated from a machine-owned, non-moving, atomic-RC `Pool`:
- **Bit-packed dynamic arrays (`[vec T]`, `text`)**: `(length * bitWidth(T) + 7) / 8` bytes. Byte-aligned widths (`8/16/32/64` bits) use direct loads/stores; sub-byte/arbitrary widths (`1`–`63` bits) use bit-offset shift/mask access.
- **Slot objects (`[*]u64`)**: fixed positional/named `[node ...]` (`slots[i]`), boxed `any` (`hdr.length = inner_ty`, `slots[0] = value`), boxed scalar `?T` (`slots[0] = value`), and closures (`hdr.length = cap_count`, `slots[0] = *emit.Fn`, `slots[1..] = captures`).
- **Deterministic teardown & acyclicity**: zero tracing/compacting GC. Every ref slot is released on overwrite, tail-loop reset (`tail_prep`), frame exit (`releaseFrame`), or failure unwind, and `Machine.close()` asserts `pool.used == 0`. Mutating `[vec any]` via `put` or `copy` runs `Pool.containsPtr` to reject cycles (`InvalidReference`).

## Parallelism, Isolation, Checkpoints & Embedding (`src/elu.zig`, `src/graph.zig`, `src/c_api.zig`)
- Each `Machine` owns an isolated `Pool`, hard fuel/byte `Allowance`, monotonic fuel slicing, cooperative quantum scheduler, and capability `grants` bitmask.
- **Emergent $N$-way auto-parallelism (`execParGroup`)**: when `k` (`2..8`) pure sibling calls have disjoint mutable arguments and available worker budget (`max_workers`), on-demand OS threads (`std.Thread.spawn`, capped by `max_workers`) share the non-moving `Pool` with carved local fuel slices and worker-local zero-capture closure headers—returning bit-identical results and left-to-right error precedence.
- `TypeTable.forEachSlot` drives both recursive RC release (`Pool.release`) and unified `ELUG` v1 serialization (`graph.view` / `graph.restore` for values and paused child machines).
- `[spawn]` deducts and monotonically attenuates parent fuel and memory with `0` ambient grants (refunding unused budgets on teardown). Host authorities are checked at both compile time and runtime.
- `src/c_api.zig` + `include/elu.h` expose the C99 embedding API (`libelu_core`) and native extension ABI (`EluExtHost`), covering runtime lifecycle, `elu_machine_open`, custom host callbacks, cooperative stepping, text/node/vec/handle helpers, stack traces, and `ELUG` v1 checkpoints.
