# Elu Spec

## 1. Syntax
- Pure `[...]` prefix forms. Comments: `#` to EOL. Whitespace: space, tab, CR, LF.
- A file, `lambda` body, or `cond`/`case` branch is a sequence of 1+ forms in a local scope; the last form is its return value.
- All types go **last** across every form (`[x T]`, `[type Name T]`, `[vec len init T]`, `[cast x T]`, `[bits x T]`, `[restore bytes T]`, `[lambda [p T] ... RetT]`).
- Literals: `nil` (`void`), `true`/`false` (`bool`), `-?[0-9]+` / `0x...` (int, default `i64`), `-?[0-9]+\.[0-9]+([eE][+-]?[0-9]+)?` (float, default `f64`), `"..."` (`text`, `\n \r \t \\ \"`), `` `...` `` / `` ``...`` `` (nestable verbatim raw `text`, trimmed, zero escaping), `:name` (`symbol`).

## 2. Types
- **Atoms**: `void`, `bool` (1-bit), `symbol` (32-bit interned ID), `i1`..`i64`, `u1`..`u64`, `f32`, `f64`, `handle`, `never`.
- **Refs**: `text`, `any`, `?T` (explicit optional: `0` = `nil`, zero-overhead for refs), `[fn [P0 P1 ...] R]`.
- **Dynamic Arrays (`vec`)**: `[vec T]` — bit-packed `(len * bitWidth(T) + 7) / 8` bytes (`u1`/`bool` = 1 bit, `u8` = 1 B, `f64` = 8 B).
- **Fixed Records & Tuples (`node`)**:
  - Positional: `[node T0 T1 ...]` (`N * 8` B slot array; 1-field `[node T0]` is valid)
  - Named: `[node :k0 T0 :k1 T1 ...]` (`N * 8` B slot array)

## 3. Core Forms & Primitives (21 + 13 Operators)
- Value binding: `[let name expr]` (flat in the enclosing scope; `[let f [lambda ...]]` binds `f` inside its own lambda body for zero-alloc tail recursion; compile-time immediates are never closure-captured)
- Type alias: `[type Name TypeExpr]`
- Lambda: `[lambda [p0 T0 ...] body... RetT]`
- Branching & Optional Unwrap: `[if cond then else]` (2-way), `[when cond body...]` (1-way `void`), `[cond [c0 body0...] ... [else body...]]` (multi-way), and `[case expr [lit0 body0...] ... [else body...]]` (constant value dispatch, compile-time duplicate rejection). Any `if`/`when`/`cond` condition may be `[let x opt]` to unwrap `?T -> T` scoped to the true branch.
- Call: `[f a0 ...]` (self tail-call compiles to zero-alloc loop)
- Containers:
  - Dynamic array: `[vec len init T]` -> `[vec T]`
  - Fixed positional: `[node e0 e1 ...]`
  - Fixed named: `[node :k0 e0 :k1 e1 ...]`
- Access & Mutation (all mutators return their mutated target `dst`/`obj`):
  - `[get x idx_or_key]` (`vec`/`text`: `u64`; fixed `node`: compile-time int or `:key`, compiled to 1 inline native load)
  - `[set x idx_or_key val]` -> `x` (fixed `node` compiles to 1 inline native store)
  - `[len x]` -> `u64`
  - `[copy dst dst_off src src_off count]` -> `dst` (overlap-safe, overflow-checked)
- Math / Bitwise / Compare / SIMD (same-type operands):
  - Scalar: `+`, `-`, `*`, `/` (traps div0/overflow), `%`, `band`, `bor`, `bxor`, `shl`, `shr` (signed = arith, unsigned = logical; traps if `>= bits`), `=`, `<`, `<=` -> `bool`
  - SIMD (3-arg on `[vec f64|f32|i64|i32|u64|u32]`): `[+ dst a b]`, `[- dst a b]`, `[* dst a b]`, `[/ dst a b]` -> `dst`
- Conversions:
  - `[cast x T]` (checked numeric, `any` box/unbox, `symbol <-> text`, `text <-> [vec u8]` UTF-8 validated, `[cast fn text]` / `[cast handle text]` recovers exact `.elu` source)
  - `[bits x T]` (equal-width non-ref scalar bitcast only)
- Modules, Machines & Reflection:
  - `[import :std :name]` / `[import :file "path.elu"]` / `[import :host :name]` (host requires grant; denied in `[spawn]`)
  - `[spawn code env fuel bytes]` -> `handle` (compiles `code` `text` with `env` = `nil` or named `[node :k v ...]` and `0` ambient grants into an isolated child machine)
  - `[step child_handle quantum]` -> `[node :status symbol :val any]` (`:ready`, `:done`, `:failed`, `:pending`)
  - `[view val]` -> `[vec u8]` (unified `ELUG` v8 portable value graph, or live paused child machine snapshot when `val` is a `handle`)
  - `[restore bytes T]` -> `T` (or `any` if `T` omitted; restores a value graph, or resumes a paused child machine when `T` is `handle`)
  - `[fail :reason]` -> `never` (aborts machine with `:reason`)

## 4. Standard Library (`std/*.elu`)
Two-layer architecture: only leaf capability modules (`fs`, `net`, `sys`, `crypto`) import `:host`; higher-level modules compose `:std`. Each module uses flat top-level `let`/`type` bindings and evaluates to a named `[node ...]`, importable via `[import :std :name]`:
- `iter`: `:range :fold :map :filter :find :zip :enumerate`
- `list`: `:new :reserve :push :pop :to-vec :slice :reverse :binary-search`
- `map`: `:new :get :set :remove` (auto-rehashing)
- `bytes`: `:slice :concat :read-u32le :hex/encode :hex/decode :base64/encode :base64/decode :base64url/encode :base64url/decode`
- `text`: `:starts-with :ends-with :find :format-int :parse-int :format-float :parse-float`
- `json`: `:parse :stringify :null :bool :num :str :arr :obj :kind :as-bool :as-num :as-str :as-arr :as-obj :at :get` (strict RFC 8259, composed over `std/text`)
- `math`: `:bnot :abs :min :max :clamp :floor :ceil :round :lerp :sqrt :hypot :exp :sin :cos :sum :product :mean :variance :dot :scale :random/new :random/next`
- `crypto`: `:sha256 :random-bytes :fnv1a :siphash :constant-time-eq`
- `fs`: `:read :write :exists :mkdir :remove :rename :stat-size`
- `net`: `:connect :listen :accept :read :write :read-bytes :write-bytes :close`
- `http`: `:parse :get` (`[get host port path]`, composed over `std/net` + `std/bytes`)
- `sys`: `:print :println :read-line :args :env :now-ns :monotonic-ns :sleep-ns :proc/run`
- `task`: `:run :run-all` (cooperative scheduler over core `spawn`/`step`)
- `pkg`: `:load-manifest :pack` (composed over `std/fs` + `std/crypto`)
- `cli`: `:args :read-line :has-flag :flag-value :repl` (composed over `std/sys`)
- `dev`: `:assert :test :run` (composed over `std/sys`; attach `:tests [node [node :name "..." :fn [lambda [] ... bool]]]` to any file for `elu test`)

## 5. Safety Model
1. **Memory & Pointer Integrity**: Machines only dereference pointers inside their own `Arena`. `[bits x T]` is statically restricted to equal-width non-ref scalars; vec/text indexing and `copy` are overflow-checked; `text` is UTF-8 validated; host sockets use a typed 1-based handle table (no raw pointers).
2. **Type & Arithmetic Soundness**: Division by zero, signed `minInt / -1`, shifts `>= bits`, out-of-range numeric casts, `any` tag mismatches, and invalid `[spawn]` targets trap cleanly.
3. **Resource Bounds & Soft-Quantum Scheduling**: Total execution is strictly bounded by `allowance.fuel` (hard cap, enforced before dynamic operations and during graph traversal), and `allowance.bytes` (heap, `CodeUnit` slabs, frame slots, scratch buffers, and transactional metadata quota with rollback on exhaustion). Cooperative scheduling uses **soft-quantum** semantics: native basic blocks settle fuel at every branch, loop back-edge, call, return, and runtime op (so a single straight-line block can overshoot `allowance.fuel` by at most its own instruction count before trapping), and a single atomic runtime op or GC pause may overrun the current `quantum` slice by at most its own cost before yielding. Hard caps bound compiler nesting (`MAX_COMPILE_DEPTH = 128`), call depth (`MAX_FRAME_DEPTH = 1024`), slots per function (`MAX_SLOTS = 255`), arity (`MAX_ARITY = 32`), child machines (`MAX_CHILDREN = 256`), and checkpoint child nesting (`MAX_CHILD_DEPTH = 16`).
4. **Capability Isolation & Attenuation**: Zero ambient I/O; child `[spawn]` machines receive `0` grants; `grants` can only shrink (`ch.grants = g & self.grants`) and are checked at both compile time and runtime.
5. **Hostile Deserialization (`ELUG` v8)**: Unified `ELUG` v8 value and machine checkpoints pre-validate header counts against input size (blocking OOM bombs), reject non-reference or unboxed-optional heap records and mismatched fixed-node lengths before allocation, validate packed `bool` vector padding bits, canonical scalars, UTF-8 validity, ref/symbol bounds, and trailing bytes, skip uninitialized frame slots via per-yield-point `init_slots` masks, serialize closures and pinned imports from source with `0` grants, and recursively checkpoint pure `.ready` child machines (`grants == 0`, no host handles) and reclaimed handles with exact bottom-up parent fuel/byte conservation. `Runtime` metadata (`types`/`symbols`/`hosts`) is single-threaded: concurrent async host callbacks under `host.runAll` must not mutate `Runtime` metadata without external synchronization.
6. **W^X Native Codegen & Host Hygiene**: Executable slabs transition strictly `RW -> RX` (never `RWX`), credit checks auto-flush within target immediates across x86-64/AArch64/RISC-V 64, and host resources close deterministically on teardown.
