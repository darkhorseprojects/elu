<img src="assets/elu-wordmark.svg" alt="Elu" height="200" align="left">

Elu is a small, statically typed language built to embed inside other programs and run untrusted code safely at native speed. It compiles straight to machine code with no interpreter or garbage collector, enforces hard fuel and memory limits on every sandbox, runs pure work in parallel automatically, and lets you checkpoint and resume live execution anywhere.

<br clear="all">

---

### Example

Allocate a vector, fill it with squares, and sum it using flat `let` bindings, callable container indexing, and implicit bodies:

```elu
[let a [vec 10 0 i64]]
[let fill [lambda [i u64]
  [when [< i [len a]]
    [put a i [* [cast i i64] [cast i i64]]]
    [fill [+ i 1]]]
  void]]
[let sum [lambda [j u64 acc i64]
  [if [< j [len a]] [sum [+ j 1] [+ acc [a j]]] acc]
  i64]]
[fill 0]
[sum 0 0]
```

Raw-string compilation with attenuated authority and isolated child machines (`` `...` `` is verbatim source text; only bindings passed in `env` are visible):

```elu
[let h [spawn `[+ x 2]` [node :x 40] [cast 10000 u64] [cast 65536 u64]]]
[let r [step h [cast 10000 u64]]]
[cast [r :val] i64]
```

- Language reference & safety model: [SPEC.md](SPEC.md)
- Compiler and runtime internals: [COMPILER.md](COMPILER.md)

## Memory, Isolation & Auto-Parallelism

- Each `Machine` owns a non-moving, budgeted atomic-RC `Pool` (`src/mem.zig`) with zero tracing/compacting GC pauses, deterministic release on frame exit/tail-loop/unwind, and runtime acyclicity checks on `[vec any]` mutation.
- Pure sibling calls (`k` in `2..8`) with disjoint mutable arguments automatically execute in parallel across on-demand OS threads (`par_group`, capped by `max_workers`) with carved local fuel slices and strict left-to-right error precedence.
- Interned types and symbols live per `Runtime` (mutex-guarded with per-machine metadata quotas); for strict multi-tenant isolation, run untrusted tenants in separate `Runtime` instances.
- Checkpoints (`ELUG` v1) serialize values, closures, pinned imports, suspended execution frames, recursive child machines, and reclaimed handle slots always with `0` grants; host handles, ambient grants, and active I/O yields are non-serializable.

## Compiler

The compiler parses source into a `Node` AST and lowers it in one pass to executable native x86-64 (SysV/Win64), AArch64 (AAPCS64), or RISC-V 64 (RV64GC) machine code with no bytecode IR and no interpreter—using a single packed C-ABI runtime dispatcher (`rtOp`) and resumable yield points.

```mermaid
flowchart LR
    src["Source (.elu)"] --> comp["AST parser & single-pass compiler (src/compile.zig)"]
    comp --> emit["Unified native emitter (src/emit.zig)"]
    emit --> jit["Native x86-64 / AArch64 / RISC-V 64"]
    jit -->|"scalar, field & loop ops"| run["Machine execution + fuel check"]
    jit -->|"pool / calls / par_group / SIMD (rtOp)"| rt["Runtime & atomic-RC Pool (src/elu.zig, src/mem.zig)"]
    rt --> jit
```

## C Embedding API

`zig build` installs the static library `zig-out/lib/libelu_core.a` alongside its C99 header `zig-out/include/elu.h` (source: `include/elu.h`, `src/c_api.zig`). Embedders can create runtimes (`elu_runtime_new`), register custom host callbacks (`elu_register_host`), open and step sandboxed machines (`elu_machine_open`, `elu_advance`, `elu_dispatch_yield`), inspect stack traces (`elu_stack_trace`), and serialize/restore `ELUG` v1 checkpoints (`elu_view`, `elu_restore`, `elu_view_machine`, `elu_restore_machine`). See `tests/c_api_test.c` for a complete example.

## Building and Running

Requires Zig 0.17.1:

```sh
zig build -Doptimize=ReleaseSmall
```

Run expressions, files, the REPL, or in-file tests:

```sh
./zig-out/bin/elu "[+ 40 2]"
./zig-out/bin/elu path/to/file.elu
./zig-out/bin/elu --ext path/to/libext.so path/to/file.elu
./zig-out/bin/elu repl
./zig-out/bin/elu test
./zig-out/bin/elu test path/to/file.elu
```

Cross-compile with `-Dtarget`:

```sh
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSmall
```

## Footprint & Performance

Measured on Linux x86-64 (2 cores, Zig 0.17.1):

- **Binary size (`ReleaseSmall`)**: `330 KB` full `elu` CLI (target native JIT backend + 16 LZ77-packed `std/*.elu` modules), `196 KB` `libelu_core.a`
- **Source size (`zig fmt`)**: ~4.44k core LOC / ~5.03k total `src/` LOC
- **Benchmarks (`ReleaseFast`)**: `~7.5 us` compile-to-native, `12.6 ms` 30M int loop, `15.2 ms` 30M float loop, `4.2 ms` 10M branches, `99.6%` of native Zig on 10M `f64` SIMD, `1.82x–1.91x` auto-parallel `fib(28)` on 2 cores

## Testing and Benchmarks

```sh
zig build test
zig build fuzz
zig build bench -Doptimize=ReleaseFast
```

## Releases

Branch pushes and pull requests run formatting, tests, and a CLI smoke test.
Pushing a version tag such as `v0.1.0` publishes CLI archives and SHA-256
checksums for Linux (x86-64, ARM64, and RISC-V 64), macOS (Intel and Apple Silicon),
and Windows (x86-64). The tag must match the version in `build.zig.zon`.

## Contributing

Keep core minimal: add to `std/*.elu` rather than adding core opcodes or syntax aliases. Verify `zig build test` passes with zero leaks before submitting.
