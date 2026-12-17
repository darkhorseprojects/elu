<img src="assets/elu.svg" alt="Elu" width="250" align="left">

[Elu](https://github.com/darkhorseprojects/elu) is an embeddable, statically typed language with bracketed prefix syntax.
It compiles directly to x86-64, AArch64 or RV64 machine code. The CLI and
C99 library share the same [compiler](docs/COMPILER.md) and runtime.

A program holds the compiled code. Each task has its own heap, stack,
capability mask and execution budget. The host advances a task until it
finishes, yields, requests a host operation, exhausts its quantum or traps.
See [Safety](docs/SAFETY.md) before embedding Elu. This is not an audited sandbox.

<br clear="all">

## Build and run

Use Zig 0.17.1. Elu links libc and needs no third-party Zig packages or JIT library.

```sh
zig build
zig build test
zig build -Doptimize=ReleaseSmall
zig build test -Doptimize=ReleaseSmall
zig-out/bin/elu run bench/matrix.elu     # 60353
zig-out/bin/elu check std/crypto.elu
zig-out/bin/elu test tests/*.elu
zig-out/bin/elu fmt tests/control.elu   # writes to stdout
tests/packages.sh
```

On Linux, `zig build` installs `bin/elu`, `include/elu.h` and
`lib/libelu_core.a` under `zig-out/`.

## Language

```elu
:main [fn []
  [let data [list i64 4 8]]
  [let old data]
  [put data [len data] 16]
  [let x [pop data]]
  [put data 0 x]
  [let both [join old data]]
  [+ [get both 0] [get both 2]]]
```

This returns `20`. The first write leaves `old` unchanged. After the pop and
replacement, `data` contains `16 8`, so `both` contains `4 8 16 8`.

- A file exports `:key expr` and keeps `[let key expr]` private. A program has
  one zero-argument `:main` in its entry file. Libraries and tests need none.
  Semicolons start line comments.
- Functions return the last expression unless `[return value]` exits earlier.
  Parameters and results default to `i64`. Write `[fn [x f64] [* x x] f64]`
  for a floating-point function. Closures capture values at creation.
- `[set x value]` preserves the type of `x`. Use `if` or `match` to choose a
  value, `do` to group expressions and `while` to repeat them.
- `[bytes n]` and `[list n]` allocate zeroed bytes and integers respectively.
  `[list bytes]` creates an empty list of byte sequences. Both bytes and lists
  use zero-based `get`, `put`, `pop`, `len`, `slice` and `join`. A `put` replaces
  an element or appends at exactly the length. A `pop` removes and returns
  the last element. Slices exclude the upper bound. `join` copies two
  sequences of the same type into a new one.
- Nodes are structural. Read the first field of `[node 42 "answer"]` with
  `[field point 0]` after binding the node to `point`.
- `[yield 13]` suspends for a reply. A parent can `spawn` and `step` a child,
  then restore it with `[spawn [save child]]`. See [yield_spawn.elu](tests/yield_spawn.elu).

## Standard library

The CLI embeds six modules. Imports make their exports available by name.

| Import | Examples |
|---|---|
| [`std.math`](std/math.elu) | `min`, `max`, `abs`, `gcd`, `square` |
| [`std.bytes`](std/bytes.elu) | `equal-bytes`, `join-with`, `base64`, `unbase64` |
| [`std.text`](std/text.elu) | `valid-utf8`, `utf8-len`, `parse-float`, `format-float` |
| [`std.json`](std/json.elu) | `json-parse`, `json-object`, `json-serialize` |
| [`std.crypto`](std/crypto.elu) | `sha256`, `hmac` |
| [`std.test`](std/test.elu) | `Test`, `test.Test`, `assert`, `eq` |

## Tools

Tests can live alongside library exports:

```elu
[import std.test]

:double [fn [x] [* x 2]]

:twice [test.Test "double 21" [fn []
  [eq [double 21] 42]
  0]]
```

`elu test file.elu` runs each exported test in a fresh task. Zero passes.
A nonzero result or trap reports `FAIL` without skipping later tests.
`elu check file.elu` verifies the code, including test bodies, without running it.
`elu fmt file.elu` prints the formatted source.

## Packages

`elu pkg path/to/pkg.elu` runs the file named by `:entry "app.elu"` beside
the manifest. `[import numbers]` loads `numbers.elu` beside the importing
file. Imported modules do not supply the program's `:main`.

## C99 embedding

```sh
cc -std=c99 -Wall -Wextra -Werror -pedantic -Izig-out/include \
  tests/c_abi.c zig-out/lib/libelu_core.a -o .zig-cache/c_abi
.zig-cache/c_abi
```

[`elu_compile`](include/elu.h) takes a source bundle, not a path. A task
retains its program. [The C example](tests/c_abi.c) saves a task at a yield,
restores it and supplies the reply. [The callback example](tests/native.c)
registers an intrinsic on one task.

## Benchmarks

```sh
bench/run.sh
```

The script needs Bash and Lua 5.4 or later. It checks eight results against
fixed checksums in Elu, Lua and Zig, then checks the Elu yield sequence from
0 through 1000. Timings include process startup.

## Status

- **Local Linux x86_64:** Debug and ReleaseSmall builds and tests, exported
  Elu tests, strict C99 embedding, packages, benchmark checksums and replay
  passed. The hot-loop tests also inspect x86-64 instruction bytes.
- **Local Linux aarch64 and riscv64 under QEMU:** the cross-built CLIs
  passed all 15 exported tests and both C99 clients passed on each target.
  The `ELUI` fixture produced identical bytes on all three Linux targets and
  resumed in all six cross-target directions. These were emulated runs,
  not native ARM or RISC-V hardware tests.
- **[CI](https://github.com/darkhorseprojects/elu/actions/workflows/ci.yml):**
  the [workflow](.github/workflows/ci.yml) schedules native Linux x86_64
  and aarch64, macOS and Windows jobs, plus the Linux replay comparison.
  Check the run for your commit for hosted results.

[MIT License](LICENSE)
