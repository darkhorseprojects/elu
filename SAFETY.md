# Elu Safety and Consistency Model

Elu enforces memory safety, deterministic teardown, resource conservation, and capability isolation mechanically across every compiler, runtime, serialization, and FFI boundary. Every invariant below is enforced by a single canonical choke point rather than ad-hoc call-site checks.

## Six Pillars

1. **Single-Owner RC & Acyclicity (`src/mem.zig`, `src/ops.zig`, `src/machine.zig`)**
   - Zero tracing/compacting GC. Every heap object lives in a machine-owned, non-moving, atomic-RC `Pool` with a 16-byte `ObjHeader { ty, length, extent, rc }`.
   - `Pool.retain` saturates at `maxInt(u32)` (immortal pin; `Pool.release` skips decrement on pinned objects) so refcounts can never wrap to `0` and trigger a UAF.
   - `Pool.release` and `Pool.containsPtr` execute iteratively using a 64-entry stack worklist with heap fallback, preventing OS-stack overflow when dropping or cycle-checking deep runtime-built chains.
   - Every heap ref write (`field_set`, `set`, `copy`) routes through `writeRef`, which runs `Pool.containsPtr` to reject cycles (`InvalidReference`), retains the new ref, and releases the overwritten ref.
   - Every ref slot is released on overwrite, tail-loop reset (`tail_prep`), frame exit (`releaseFrame`), or failure unwind (`unwindFrames`). `Machine.deinit()` (shared by `Machine.close()` and parallel worker teardown) asserts `pool.used == 0` for non-shared pools.
   - Deep cloning (`cloneVal`) caps recursion at depth `64`, retains copied ref slots before recursing, and releases via `errdefer` on OOM/error so partial clones never leak or underflow RC.

2. **Total Boundary Validation (`src/parse.zig`, `src/machine.zig`, `src/graph.zig`, `src/c_api.zig`)**
   - Untrusted inputs from source text, `ELUG` v1 bytes, and C/extension callers are validated at entry before mutating runtime state or executing native code.
   - `Machine.validateValue` validates `expected < types.count()`, exact `TypeId` match, scalar normalization (`normScalar`), live heap pointer alignment/RC (`Pool.isLive`), host handle bounds, and `objMatches`.
   - `ELUG` v1 decoding (`decodeCommon`) validates magic/version/kind/counts, UTF-8 text/symbols/field names, boxed-opt/union (tag `< fields.len`)/record/any/bool-vec payload lengths and padding bits, non-`never` `any` payloads, closure `(unit, fn)` indices and signatures, and runs a single O(V+E) 3-color DFS pass that simultaneously decodes slots, rejects cycles, and caps graph depth at `64`.

3. **Resource Conservation & Monotonic Attenuation (`src/machine.zig`, `src/ops.zig`, `src/graph.zig`, `src/emit.zig`)**
   - Fuel, heap bytes, metadata bytes (`MAX_META_BYTES`), and executable code bytes (`MAX_CODE_BYTES`) are charged *before* allocation or bulk work (`node_dyn`, `copy`, `vector`, `allocObj`, `CodeUnit.seal`).
   - `[spawn]` and `restoreKind` deduct child fuel and memory from the parent with `0` ambient grants and refund unused budgets on teardown.
   - Nested child machines in `ELUG` v1 checkpoints share one mutable `*Allowance` budget across the entire restore tree so nested children cannot inflate parent fuel or memory limits.
   - `execParGroup` deducts total worker fuel (`fuel - wm.fuel`) from both `m.fuel` and the active cooperative quantum slice (`cur_slice`) before resuming.

4. **Capability Isolation (`src/compile.zig`, `src/host.zig`, `src/pkg.zig`)**
   - Host authorities are gated by bitmask `grants` at both compile time and runtime.
   - `[spawn]` child machines and `pkg.elu` manifest evaluation execute with `grants = 0`.
   - Importing `pkg` modules and loading native extensions require `grants == ALL_GRANTS`.
   - Package git invocations (`remote add`, `ls-remote`) terminate options with `--` before untrusted URLs.

5. **Transactional Metadata & Concurrency Safety (`src/elu.zig`, `src/type.zig`, `src/machine.zig`, `src/ops.zig`)**
   - Shared `Runtime` tables (`types`, `syms`, `cleanups`) are mutex-guarded.
   - `MetaTx` snapshots `(types, syms, meta_gen)` under `lockMeta()`, increments atomic `meta_gen` on commit, and skips rollback if `meta_gen` advanced so concurrent compiles or restores never truncate committed metadata.
   - `execParGroup` checks transitive `Pool.containsPtr` disjointness between every mutable argument and all sibling arguments and captured closures before spawning worker threads, and enforces deterministic left-to-right error precedence.

6. **W^X & Total Native Lowering (`src/emit.zig`, `src/native/*.zig`)**
   - Executable slabs transition strictly `RW -> RX` (`vmAlloc` -> emit -> `vmProtect`) and account `code_bytes` immediately after `vmAlloc` (paired with `errdefer` rollback).
   - Native emitters (`x86_64`, `aarch64`, `riscv64`) check all immediate/offset widths (`u12`/`i12` slot offsets, branch ranges, arity, frame sizes) and return `CompileError` instead of panicking.

---

## Compiler & Runtime Check Matrix

| Boundary | Required Checks | Failure Mode |
| --- | --- | --- |
| **Parser (`src/parse.zig`)** | Nesting depth `<= MAX_COMPILE_DEPTH`; balanced `[...]`; terminated `"` and `` ` `` literals before EOF; valid UTF-8 and escape sequences. | `SyntaxError` / `InvalidUtf8` with source span (`Diag`). |
| **Compiler (`src/compile.zig`)** | Bidirectional expected-type propagation & integer width bounds; `match` exhaustiveness (union, `?T`, `bool`) computed before arm emission; callee/arity/type pre-validation before emitting `par_group` args; compile-time grant checks; import cycle detection. | `CompileError` (`TypeMismatch`, `SyntaxError`, `UnauthorizedHost`, etc.). |
| **Native Emitters (`src/emit.zig`, `src/native/*.zig`)** | `code_bytes <= MAX_CODE_BYTES` accounted immediately on `vmAlloc`; strict `RW -> RX` W^X; AArch64 `u12` (`<= 4095 * 8`) and RISC-V `i12` (`<= 2047`) slot offset bounds. | `InvalidForm` / `OutOfMemory` (never `@intCast` panic). |
| **Heap & RC (`src/mem.zig`, `src/machine.zig`, `src/ops.zig`)** | `allocBytes` length `<= maxInt(u32)`; `node_dyn` count `<= maxInt(u32)` and fuel charged before alloc; saturating `u32` RC pin; iterative `Pool.release` & `Pool.containsPtr` (no OS-stack overflow on deep chains); `writeRef` cycle check on all ref mutations; `cloneVal` depth `<= 64` + `errdefer` release; `pushFrame` / `.step` / `ReplSession` balanced `errdefer` teardown; `pool.used == 0` assert in `deinit()`. | `MemoryExhausted` / `FuelExhausted` / `InvalidReference` / `StackOverflow` with zero leaked bytes. |
| **Parallel Dispatch (`src/ops.zig`)** | Pure callees (`2..8`); transitive `Pool.containsPtr` disjointness across sibling args and closures; `active_workers < max_workers`; worker teardown via `wm.deinit()`; parent `cur_slice` sync; left-to-right error precedence. | Falls back to sequential execution when non-disjoint or saturated; deterministic failure propagation. |
| **ELUG v1 (`src/graph.zig`)** | Peek `Hdr` before decode; reject non-ref, unboxed-opt, out-of-range union tags, bad-length, or `any(never)` records; single-pass O(V+E) DFS decode + acyclicity + depth `<= 64`; shared `*Allowance` budget across nested children (`depth <= 16`); contiguous `slots_off`, type-matched `ret_slot`, non-null/matching `closure`, `errdefer` slot release, exact EOF. | `MalformedGraph` / `InsufficientAllowance` / `FuelExhausted` / `MemoryExhausted` with full rollback. |
| **Host & Packages (`src/host.zig`, `src/pkg.zig`)** | `grants == ALL_GRANTS` for `pkg` imports and native extensions; `0`-grant sandbox for `pkg.elu`; `--` before git URLs; cross-platform `HostCtx.getEnv`; `errdefer` on host-allocated vecs (`hOp(.args)`) and `loaded_exts`. | `UnauthorizedHost` / `CommandFailed` / `MemoryExhausted`. |
| **C ABI & Extensions (`src/c_api.zig`)** | Null-pointer checks; `TypeId < types.count()` in host registration, `intern_*` (including `intern_union`), `alloc_union`, `borrow_union`, and `borrow_slots`; `Pool.isLive` + `h.ty == val.ty` + tag bounds in `borrow_union`/`borrow_slots`; `validateValue` on `HostTramp` returns, `elu_advance` replies, and `elu_view`; per-call `HostTramp` `ext_refs` reclamation; `Runtime.cleanups` tracks both `HostTramp` and loaded `DynLib` handles (failing on OOM instead of dropping); NUL-terminated `Runtime.syms` for `fail_reason`. | Returns `-1` / `0` / `NULL` with balanced RC and zero leaked handles or libraries. |
