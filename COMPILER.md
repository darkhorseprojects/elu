# Elu Compiler and Runtime

See [SAFETY.md](SAFETY.md) for the memory safety, acyclicity, resource conservation, capability isolation, and boundary-validation model.

## Pipeline
1. **Parser & AST (`src/parse.zig`)**: tokenizes and parses `.elu` source into a `Node` AST with source span capture for diagnostics (`Diag`) and raw-string / escaped-text literal decoding.
2. **Single-pass compiler (`src/compile.zig`)**: lowers `Node` AST directly to native machine code through `emit.Builder` (`src/emit.zig`) without building a bytecode IR or interpreter. `compileExpr` propagates `(expected_type, tail)` downward so numeric literals adopt their target width (`i1`–`i64`, `u1`–`u64`, `f32`, `f64`), compile-time immediates fold without closure capture, self tail-calls emit in-place loops (`tail_prep`), and pure sibling calls (`2..8`) emit `par_group` auto-parallel dispatch. Modules are compiled once per canonical `origin` into `ModEntry` records carrying both the runtime module thunk and compile-time `TypeExport` aliases (`[let [:fn :TypeName] [import ...]]`).
3. **Type table (`src/type.zig`)**: interns all types per `Runtime` as `u32` `TypeId`s (`Kind`: `unit`, `bool`, `symbol`, `never`, `any`, `int`, `float`, `handle`, `node`, `fn_type`, `opt`).
4. **Unified native emitter (`src/emit.zig`, `src/native/x86_64.zig`, `src/native/aarch64.zig`, `src/native/riscv64.zig`)**: emits executable x86-64 (SysV/Win64), AArch64 (AAPCS64), or RISC-V 64 (RV64GC) code directly into `CodeUnit` slabs.
   - Fast scalars (`i1`–`i64`, `u1`–`u64`, `f64`, `bool`, `symbol`), comparisons, branches, fixed `node` field loads/stores, `len`, self tail-calls, and returns lower directly to native instructions with register caching and direct fuel checks at every branch, back-edge, call, return, and runtime op.
   - Heap allocations, dynamic calls, `par_group`, SIMD (`vector`), `cast`, `clone`, `spawn`/`step`, and `view`/`restore` invoke `ops.rtOp` (`src/ops.zig`) via compact 64-bit packed `OpTag` descriptors (`packOp`).

## Memory Layout (`src/mem.zig`, `src/type.zig`)
Every heap object begins with a 16-byte `ObjHeader { ty: u32, length: u32, extent: u32, rc: u32 }` allocated from a machine-owned, non-moving, atomic-RC `Pool`:
- **Bit-packed dynamic arrays (`[list T]`, with `bytes` = `[list u8]`)**: `(length * bitWidth(T) + 7) / 8` bytes. Byte-aligned widths (`8/16/32/64` bits) use direct loads/stores; sub-byte/arbitrary widths (`1`–`63` bits) use bit-offset shift/mask access.
- **Slot objects (`[*]u64`)**: fixed positional/named `[node ...]` (`slots[i]`), boxed `any` (`hdr.length = inner_ty`, `slots[0] = value`), boxed scalar `?T` (`slots[0] = value`), and closures (`hdr.length = cap_count`, `slots[0] = *emit.Fn`, `slots[1..] = captures`).

## Runtime, Host, Packages & CLI (`src/elu.zig`, `src/machine.zig`, `src/ops.zig`, `src/graph.zig`, `src/c_api.zig`, `src/host.zig`, `src/pkg.zig`, `src/cli.zig`)
- `src/elu.zig` owns `Runtime` (interned types/symbols, host registry, origin-aware `SourceResolver`, C-ABI `Value`), `src/machine.zig` owns `Machine` (isolated `Pool`, fuel/byte `Allowance`, generational `Handle` table, cooperative quantum scheduler, `grants`), and `src/ops.zig` implements `rtOp` and `execParGroup`.
- **Emergent $N$-way auto-parallelism (`execParGroup`)**: when `k` (`2..8`) pure sibling calls are eligible and worker budget is available (`max_workers`), on-demand OS threads (`std.Thread.spawn`) share the non-moving `Pool` with carved local fuel slices and worker-local zero-capture closure headers—returning bit-identical results.
- `TypeTable.forEachSlot` drives both recursive RC release (`Pool.release`) and unified `ELUG` v1 serialization (`src/graph.zig`: `view` / `restore` for values and paused child machines).
- `src/c_api.zig` + `include/elu.h` expose the C99 embedding API (`libelu_core`) and native extension ABI (`EluExtHost`: `alloc_bytes`, `alloc_slots`, `register_handle`, `get_handle`, `close_handle`, plus type/symbol helpers). `Value` is `extern struct { ty: TypeId, bits: u64 }` and is aliased directly as `CValue`.
- `src/host.zig` registers built-in host capabilities (`fs`, `net`, `sys`, `crypto`) and LZ77-packed `std/*.elu` modules; `src/pkg.zig` implements `pkg.elu` manifest evaluation, content-addressed git caching (`$ELU_CACHE/p/<rev>/`), automatic `:build` + `:ext` loading, and `init`/`add`/`fetch`; `src/cli.zig` is the CLI entrypoint (`run`, `init`, `add`, `fetch`, `repl`, `test`, file/expr).
