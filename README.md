<img src="assets/elu-wordmark.svg" alt="Elu" height="200" align="left">

Elu is a small, statically typed, embeddable programming language that compiles straight to native machine code in a single pass with no bytecode or interpreter. Built around atoms, bit-packed nodes, and capability-isolated machines, it runs sandboxed code with fuel and memory budgets, explicit capability grants, and portable value/machine checkpoints.

<br clear="all">

---

### Example

Allocate a vector, fill it with squares, and sum it using flat `let` bindings and implicit bodies:

```elu
[let a [vec 10 0 i64]]
[let fill [lambda [i u64]
  [when [< i [len a]]
    [set a i [* [cast i i64] [cast i i64]]]
    [fill [+ i 1]]]
  void]]
[let sum [lambda [j u64 acc i64]
  [if [< j [len a]] [sum [+ j 1] [+ acc [get a j]]] acc]
  i64]]
[fill 0]
[sum 0 0]
```

Raw-string compilation with attenuated authority and core isolated machines (`` `...` `` is verbatim source text; only bindings passed in `env` are visible):

```elu
[let h [spawn `[+ x 2]` [node :x 40] 10000 65536]]
[let r [step h 10000]]
[cast [get r :val] i64]
```

- Language reference & safety model: [SPEC.md](SPEC.md)
- Compiler and runtime internals: [COMPILER.md](COMPILER.md)

## Isolation & Checkpoints

- Each `Machine` has its own mark-compact heap, hard fuel/memory/metadata budgets, soft-quantum cooperative scheduling, and capability grant mask.
- Interned types and symbols live per `Runtime` (with per-machine metadata quotas); for strict multi-tenant isolation, run untrusted tenants in separate `Runtime` instances.
- Checkpoints serialize values, closures, pinned imports, suspended execution frames, recursive child machines, and reclaimed handle slots always with `0` grants; host handles, ambient grants, and active I/O yields are non-serializable.

## Compiler

Single-pass compilation emits linked executable native x86-64 (SysV/Win64), AArch64 (AAPCS64), or RISC-V 64 (RV64GC) machine code directly from source with no AST, no bytecode IR, and no interpreter—using direct typed C-ABI runtime calls and native continuations.

```mermaid
flowchart LR
    src["Source (.elu)"] --> comp["Single-pass compiler (src/compile.zig)"]
    comp --> emit["Unified native emitter (src/emit.zig)"]
    emit --> jit["Native x86-64 / AArch64 / RISC-V 64"]
    jit -->|"scalar, field & loop ops"| run["Machine execution + fuel check"]
    jit -->|"heap / calls / SIMD (rtOp)"| ops["Runtime ops + GC (src/ops.zig, src/heap.zig)"]
    ops --> jit
```

## C Embedding API

`zig build` installs the static library `zig-out/lib/libelu_core.a` alongside its C99 header `zig-out/include/elu.h` (source: `include/elu.h`, `src/c_api.zig`). Embedders can create runtimes (`elu_runtime_new`), register custom host callbacks (`elu_register_host`), compile and step sandboxed machines (`elu_compile`, `elu_machine_new`, `elu_advance`), inspect stack traces (`elu_stack_trace`), and serialize/restore `ELUG` v8 checkpoints (`elu_view`, `elu_restore`, `elu_view_machine`, `elu_restore_machine`). See `tests/c_api_test.c` for a complete example.

## Building and Running

Requires Zig 0.17.1:

```sh
zig build -Doptimize=ReleaseSmall
```

Run expressions, files, the REPL, or in-file tests:

```sh
./zig-out/bin/elu "[+ 40 2]"
./zig-out/bin/elu path/to/file.elu
./zig-out/bin/elu repl
./zig-out/bin/elu test
./zig-out/bin/elu test path/to/file.elu
```

Cross-compile with `-Dtarget`:

```sh
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSmall
```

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

Keep core minimal: add to `std/*.elu` rather than adding core opcodes or syntax aliases. Format with `zig fmt build.zig build.zig.zon src/ tests/ bench/` and verify `zig build test` passes with zero leaks before submitting.
