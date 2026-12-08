# Elu Compiler and Runtime

## Pipeline
1. **Single-pass compiler (`src/compile.zig`)**: parses source directly into flat 8-byte `Op` instructions (`src/code.zig`) without building an AST. `compileExpr` propagates `(expected_type, dest)` downward so numeric literals adopt their target width (`i1`–`i64`, `u1`–`u64`, `f32`, `f64`) and tail calls emit `tail_self` / `tail` in place.
2. **Type table (`src/type.zig`)**: interns all types as `u32` IDs. Integers share `Kind.int { signed, bits }`, floats share `Kind.float { bits }`, and dynamic/fixed heap structures share `Kind.node`.
3. **Linear native lowering (`src/lower.zig`, `src/native/x86_64.zig`, `src/native/aarch64.zig`, `src/native/riscv64.zig`)**: lowers every function in one pass into executable pages (`vmAlloc` + `vmProtect`).
   - All integer widths (`i1`–`i64`, `u1`–`u64`), `f64`, `bool`, `symbol` (32-bit interned atom), comparisons, branches, `len`, `tail_self`, and `ret` emit x86-64 (SysV/Win64), AArch64 (AAPCS64), or RISC-V 64 (RV64GC) instructions directly (other architectures fall back to the portable interpreter) into registers (narrow ints append a 2-instruction `shl` + `sar`/`shr` width fixup).
   - Heap allocations, calls, `vector` SIMD, `compile`, and `view`/`restore` spill registers, invoke `Machine.rtStep(ctx, pc)`, and reload.
   - Loop optimizations: in-place `tail_self` register coalescing, single-instruction fuel credit decrement (`sub r12, cost; jl yield`), bottom-tested loops with 2-byte short backward `jcc`, and immediate ALU encodings.

## Memory Layout (`src/heap.zig`, `src/type.zig`)
Every heap object has a 16-byte `ObjHeader { ty: u32, length: u32, extent: u32, scratch: u32 }` and uses one of two payload layouts:
- **Bit-packed dynamic node** (`[node T]`, `text`): `(length * bitWidth(T) + 7) / 8` bytes. Byte-aligned widths (`8/16/32/64` bits) use direct byte loads/stores; other widths (`1`–`63` bits) use bit-offset shift/mask access.
- **Slot node (`[*]u64`)**: fixed `[node ...]` (`slots[i]`), `union` (`hdr.length = tag`, `slots[0] = value`), `any` (`hdr.length = inner_ty`, `slots[0] = value`), and closures (`hdr.length = cap_count`, `slots[0] = *Code`, `slots[1..] = captures`).

## GC, Isolation, and Graph Serialization (`src/heap.zig`, `src/graph.zig`, `src/machine.zig`)
- Each `Machine` owns an isolated virtual-memory `Arena` and fuel/byte `Allowance`.
- `TypeTable.forEachRef` drives both mark-compact GC (`Arena.collect`) and cross-runtime graph serialization (`graph.view` / `graph.restore`).
- `Machine.spawnChild` deducts and monotonically attenuates fuel, memory, and host `grants` (refunding unused budgets on `close`). `Machine.invoke` checks `grants` on every host call, and nested `[compile ...]` executes with `0` ambient host grants.
