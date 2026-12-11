# Elu Spec

## 1. Syntax
- Pure `[...]` prefix forms. Comments: `#` to EOL. Whitespace: space, tab, CR, LF.
- A file, `lambda` body, or `cond`/`case` branch is a sequence of 1+ forms in a local scope; the last form is its return value.
- All types go **last** across every form (`[x T]`, `[type Name T]`, `[vec len init T]`, `[cast x T]`, `[bits x T]`, `[restore bytes T]`, `[lambda [p T] ... RetT]`).
- Literals: `nil` (`void`), `true`/`false` (`bool`), `-?[0-9]+` / `0x...` (int, default `i64`), `-?[0-9]+\.[0-9]+([eE][+-]?[0-9]+)?` (float, default `f64`), `"..."` (`bytes`, `\n \r \t \\ \"`), `` `...` `` / `` ``...`` `` (nestable verbatim source literals, trimmed, zero escaping; evaluates to `bytes`), `:name` (`symbol`).

## 2. Types
- **Atoms**: `void`, `bool` (1-bit), `symbol` (32-bit interned ID), `i1`..`i64`, `u1`..`u64`, `f32`, `f64`, `handle`, `never`.
- **Refs**: `bytes` (built-in alias for `[list u8]`), `any`, `?T` (explicit optional: `0` = `nil`, zero-overhead for refs), `[fn [P0 P1 ...] R]`.
- **Dynamic Arrays (`vec`)**: `[vec T]` — bit-packed `(len * bitWidth(T) + 7) / 8` bytes (`u1`/`bool` = 1 bit, `u8` = 1 B, `f64` = 8 B).
- **Fixed Records & Tuples (`node`)**:
  - Positional: `[node T0 T1 ...]` (`N * 8` B slot array; 1-field `[node T0]` is valid)
  - Named: `[node :k0 T0 :k1 T1 ...]` (`N * 8` B slot array)

## 3. Core Forms & Primitives (21 + 13 Operators)
- Value binding: `[let name expr]` (flat in the enclosing scope; `[let [:a :b :TypeName] mod]` destructures node fields and compile-time exported `[type]` aliases; `[let f [lambda ...]]` binds `f` inside its own lambda body for zero-alloc tail recursion; compile-time immediates are never closure-captured)
- Type alias: `[type Name TypeExpr]` (top-level `[type]` aliases in a module are exported at compile time alongside `:key` fields without altering the runtime `node` layout)
- Lambda: `[lambda [p0 T0 ...] body... RetT]`
- Branching & Optional Unwrap: `[if cond then else]` (2-way), `[when cond body...]` (1-way `void`), `[cond [c0 body0...] ... [else body...]]` (multi-way), and `[case expr [lit0 body0...] ... [else body...]]` (constant value dispatch, compile-time duplicate rejection). Any `if`/`when`/`cond` condition may be `[let x opt]` to unwrap `?T -> T` scoped to the true branch.
- Call: `[f a0 ...]` (self tail-call compiles to zero-alloc loop; `2..8` pure sibling calls with disjoint mutable args auto-parallelize via `par_group`)
- Containers:
  - Dynamic array: `[vec len init T]` -> `[vec T]`
  - Fixed positional: `[node e0 e1 ...]`
  - Fixed named: `[node :k0 e0 :k1 e1 ...]`
- Access, Mutation & Deep Copy (all mutators return their mutated target `dst`/`obj`):
  - Callable container indexing: `[x k0 k1 ...]` (`[list T]`/`bytes`: `u64`; fixed `node`: compile-time int or `:key`, compiled to 1 inline native load)
  - Path mutation: `[put x k0 ... val]` -> `x` (fixed `node` compiles to 1 inline native store; `[vec any]` checks acyclicity via `containsPtr`)
  - `[len x]` -> `u64`
  - `[copy dst dst_off src src_off count]` -> `dst` (overlap-safe, overflow-checked, acyclicity-checked on `[vec any]`)
  - `[clone x]` -> deep structural copy of `x`
- Math / Bitwise / Compare / SIMD (same-type operands):
  - Scalar: `+`, `-`, `*`, `/` (traps div0/overflow), `%`, `band`, `bor`, `bxor`, `shl`, `shr` (signed = arith, unsigned = logical; traps if `>= bits`), `=`, `<`, `<=` -> `bool`
  - SIMD (3-arg on `[vec f64|f32|i64|i32|u64|u32]`): `[+ dst a b]`, `[- dst a b]`, `[* dst a b]`, `[/ dst a b]` -> `dst`
- Conversions:
  - `[cast x T]` (checked numeric, `any` box/unbox, `symbol <-> bytes`, `[cast fn bytes]` / `[cast handle bytes]` recovers exact `.elu` source)
  - `[bits x T]` (equal-width non-ref scalar bitcast only)
- Modules, Machines & Reflection:
  - `[import :pkg]` (resolves dependency `:pkg` from the nearest `pkg.elu`) / `[import :std :name]` / `[import :file "path.elu"]` (resolved relative to the importing file) / `[import :host :name]` (host requires grant; denied in `[spawn]`)
  - `[spawn code env fuel bytes]` -> `handle` (compiles `code` `bytes` with `env` = `nil` or named `[node :k v ...]` and `0` ambient grants into an isolated child machine)
  - `[step child_handle quantum]` -> `[node :status symbol :val any]` (`:ready`, `:done`, `:failed`, `:yield`)
  - `[view val]` -> `[vec u8]` (unified `ELUG` v1 portable value graph, or live paused child machine snapshot when `val` is a `handle`)
  - `[restore bytes T]` -> `T` (or `any` if `T` omitted; restores a value graph, or resumes a paused child machine when `T` is `handle`)
  - `[fail :reason]` -> `never` (aborts machine with `:reason`)

## 4. Standard Library (`std/*.elu`)
Two-layer architecture: only leaf capability modules (`fs`, `net`, `sys`, `crypto`) import `:host`; higher-level modules compose `:std`. Each module uses flat top-level `let`/`type` bindings and evaluates to a named `[node ...]`, importable via `[import :std :name]`:
- `iter`: `:range :fold :map :filter :find :zip :enumerate`
- `list`: `:new :reserve :push :pop :to-vec :slice :reverse :binary-search`
- `map`: `:new :get :set :remove` (auto-rehashing)
- `bytes`: `:slice :read-u32le :hex :base64 :base64url (each {:encode :decode})` (variadic concatenation is built-in via `[join a b ...]` for any `[list T]` including `bytes`)
- `text`: `:starts-with :ends-with :find :split :join-with :trim :format-int :parse-int :format-float :parse-float`
- `json`: `:parse :stringify :null :bool :num :str :arr :obj :kind :as-bool :as-num :as-str :as-arr :as-obj :at :get` (plus compile-time types `:Value`, `:Entry`; strict RFC 8259, composed over `std/text`)
- `math`: `:bnot :abs :min :max :clamp :floor :ceil :round :lerp :sqrt :hypot :exp :sin :cos :sum :product :mean :variance :dot :scale :random/new :random/next`
- `crypto`: `:sha256 :random-bytes :fnv1a :siphash :constant-time-eq`
- `fs`: `:read :write :exists :mkdir :remove :rename :stat-size`
- `net`: `:connect :listen :accept :read :write :read-bytes :write-bytes :close`
- `http`: `:parse :get` (`[get host port path]`, composed over `std/net` + `std/bytes`)
- `sys`: `:print :println :read-line :args :env :now-ns :monotonic-ns :sleep-ns :proc ({:run})`
- `task`: `:run :run-all` (cooperative scheduler over core `spawn`/`step`)
- `pkg`: `:load-manifest :pack` (composed over `std/fs` + `std/crypto`)
- `cli`: `:args :read-line :has-flag :flag-value :repl` (composed over `std/sys`)
- `dev`: `:assert :test :run` (composed over `std/sys`; attach `:tests [node [node :name "..." :fn [lambda [] ... bool]]]` to any file for `elu test`)

## 5. Safety Model
1. **Non-Moving Atomic-RC Memory & Acyclicity**: Each machine allocates from a budgeted, non-moving atomic-RC `Pool` with zero tracing/compacting GC. Every reference is deterministically released on overwrite, tail-loop reset, frame exit, or failure unwind (`Machine.close()` asserts `pool.used == 0`). `[vec any]` mutations (`put`/`copy`) enforce acyclicity via `containsPtr` (`InvalidReference`). `[bits x T]` is statically restricted to equal-width non-ref scalars; list/bytes indexing and `copy` are overflow-checked; host and extension resources share a generational handle table (`MAX_HANDLES = 4096`).
2. **Type & Arithmetic Soundness**: Division by zero, signed `minInt / -1`, shifts `>= bits`, out-of-range numeric casts, `any` tag mismatches, and invalid `[spawn]` targets trap cleanly.
3. **Resource Bounds & Soft-Quantum Scheduling**: Total execution is bounded by `allowance.fuel` (monotonically sliced across child/parallel machines and enforced before dynamic operations and during graph traversal) and `allowance.bytes` (pool objects, `CodeUnit` slabs, frame slots, scratch buffers, and transactional metadata quota with rollback on exhaustion). Hard caps bound compiler nesting (`MAX_COMPILE_DEPTH = 128`), call depth (`4096`), slots per function (`255`), arity (`MAX_ARITY = 32`), handles (`MAX_HANDLES = 4096`), and checkpoint child nesting (`MAX_CHILD_DEPTH = 16`).
4. **Deterministic Auto-Parallelism**: `par_group` dispatches `2..8` pure sibling calls across worker threads sharing the parent's non-moving `Pool` with carved local fuel slices only when mutable arguments are provably disjoint. Results and failure reasons follow strict left-to-right order, matching single-threaded execution (`max_workers = 0`).
5. **Capability Isolation & Attenuation**: Zero ambient I/O; child `[spawn]` machines receive `0` grants; `grants` are checked at both compile time and runtime; `Runtime` metadata (`types`/`symbols`/`hosts`) is mutex-guarded.
6. **Hostile Deserialization (`ELUG` v1)**: Unified `ELUG` v1 value and machine checkpoints pre-validate header counts, reject invalid heap records and mismatched fixed-node lengths, validate packed `bool` vector padding bits, canonical scalars, UTF-8 validity, ref/symbol bounds, and trailing bytes, free partially decoded objects safely via `Pool.freeRaw` on malformed input, serialize closures and pinned imports from source with `0` grants, and recursively checkpoint pure `.ready` child machines (`grants == 0`, no host handles) with exact bottom-up fuel/byte conservation.
7. **W^X Native Codegen & Host Hygiene**: Executable slabs transition strictly `RW -> RX` (never `RWX`), credit checks auto-flush within target immediates across x86-64/AArch64/RISC-V 64, and host/extension resources close deterministically on teardown.

## 6. File-as-Node, Packages (`pkg.elu`) & Native Extensions
- Any `.elu` file with top-level `:key val` fields compiles directly to a `[node ...]` (`[let]` bindings stay private locals; top-level `[type]` aliases are exported at compile time for `[let [:a :MyType] [import ...]]`; `[import]` compiles each module once per canonical origin in an isolated frame).
- Containers (`node`, `[list T]`, `bytes`) are directly callable with path keys (`[bytes :base64url :encode]`, `[rows 0 :id]`); `[put obj k... val]` mutates by path; `[let [:a :b] mod]` destructures node fields and exported types.
- `pkg.elu` is a standard Elu file-as-node evaluated with `0` grants (`:name`, `:version`, `:entry`, optional `:build`, optional `:ext` library stem, and `:deps [node :dep [node :git "..." :rev "..."] ...]`, or `:path "..."` for local overrides).
- Native extensions declare `:build` and `:ext` in their `pkg.elu` and are built and loaded automatically on `[import :name]` or `elu fetch` (entrypoint `bool elu_ext_init(const EluExtHost *host)` in `include/elu.h`; `[spawn]` sandboxes still inherit `0` grants).
