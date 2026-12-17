# Safety and trust boundary

**Run untrusted source and checkpoints in a separate process with OS resource
limits.** Elu runs native code in the embedding process. The verifier checks a
function's tape before planning. It does not check the instructions that the
allocator, encoders and relocation code produce. Those components, the runtime
and any host callbacks must be trusted. See [`src/core/codegen/emit.zig:138-158`](../src/core/codegen/emit.zig#L138-L158), [`src/core/codegen/emit.zig:59-73`](../src/core/codegen/emit.zig#L59-L73),
[`src/core/task.zig:117-126`](../src/core/task.zig#L117-L126) and [`src/core/task.zig:447-459`](../src/core/task.zig#L447-L459).

## What a task owns

A program holds code, source, literals and entry metadata. Each task retains
the program and owns a separate stack, allocation list, turn log and authority
mask. Destroying the task walks its allocations and releases the program.
Reference counts and task state are mutable, not atomic. Serialize program
reference changes and never step or destroy a task while it is running.
See [`src/core/task.zig:14-22`](../src/core/task.zig#L14-L22), [`src/core/task.zig:53-63`](../src/core/task.zig#L53-L63) and [`src/core/task.zig:81-116`](../src/core/task.zig#L81-L116).

`elu_step` returns a tag and scalar words. A zero quantum polls the state.
Done and trap are terminal. Otherwise the task records the quantum and reply,
then swaps from the caller's stack to the guest's. A yield or host request
suspends that stack; the next positive step supplies the reply.
See [`include/elu.h:7-22`](../include/elu.h#L7-L22), [`src/core/task.zig:117-153`](../src/core/task.zig#L117-L153), [`src/core/task.zig:243-248`](../src/core/task.zig#L243-L248) and the stack switches
in [`src/core/codegen/x64.zig:186-219`](../src/core/codegen/x64.zig#L186-L219), [`src/core/codegen/arm64.zig:141-185`](../src/core/codegen/arm64.zig#L141-L185) and [`src/core/codegen/rv64.zig:174-244`](../src/core/codegen/rv64.zig#L174-L244).

### Code publication

The emitter resolves calls before the runtime publishes code. Linux copies
into writable pages, then changes them to read/execute. Windows uses
`VirtualProtect` and flushes the instruction cache. Apple Silicon uses
`MAP_JIT` with per-thread write protection during the copy, rather than a
process-wide permission transition. The platform code also handles instruction
cache invalidation. W^X controls when code can be written; it cannot make
incorrectly generated instructions safe. See [`src/core/codegen/emit.zig:69-73`](../src/core/codegen/emit.zig#L69-L73), [`src/core/task.zig:29-36`](../src/core/task.zig#L29-L36)
and [`src/host/sys.zig:15-35`](../src/host/sys.zig#L15-L35).

## Values and memory

An entry must have no arguments or captures and cannot return an object.
The type rules distinguish object references from scalar words, check field
and call types, and reject object-valued yields. A child step returns a node
containing tag, trap and value, not a pointer into its heap. See
[`src/core/reduce.zig:172-175`](../src/core/reduce.zig#L172-L175), [`src/core/reduce.zig:191-221`](../src/core/reduce.zig#L191-L221) and [`src/core/task.zig:325-337`](../src/core/task.zig#L325-L337).

The [planner](COMPILER.md#perceus-ownership-on-edges) decides when an owner
must be duplicated or dropped. The runtime starts each allocation at one
reference. On the last release it follows the reference mask, releases linked
fields and frees the allocation. A node marks individual fields, an object
list marks all elements, and a closure reserves its first word for the code
address. Reading a linked field or element retains it. See [`src/core/task.zig:64-80`](../src/core/task.zig#L64-L80),
[`src/core/task.zig:190-216`](../src/core/task.zig#L190-L216), [`src/core/task.zig:271-287`](../src/core/task.zig#L271-L287), [`src/core/task.zig:318-337`](../src/core/task.zig#L318-L337) and [`src/core/task.zig:362-372`](../src/core/task.zig#L362-L372).

### Why a valid index is not enough

Suppose `old` and `data` still refer to the same bytes. A write through
`data` must preserve the bytes visible through `old`, even if the index is
a constant. The compiler requires both a verified direct store and uniqueness.
The runtime instead checks `if (o.rc > 1)` and clones shared storage before
changing it. See [`src/core/reduce.zig:622-638`](../src/core/reduce.zig#L622-L638), [`src/core/plan.zig:40-46`](../src/core/plan.zig#L40-L46), [`src/core/codegen/emit.zig:287-301`](../src/core/codegen/emit.zig#L287-L301) and
[`src/core/task.zig:338-345`](../src/core/task.zig#L338-L345).

- A read needs `index < len`. A write at `len` appends; a larger index traps.
  Byte writes above 255 trap. Replacing a linked element drops its old
  reference. See [`src/core/task.zig:338-345`](../src/core/task.zig#L338-L345) and [`src/core/task.zig:353-371`](../src/core/task.zig#L353-L371).
- A pop requires a nonempty sequence. It transfers the last element to the
  caller. At capacity 64 or above, reaching quarter occupancy halves the
  capacity. See [`src/core/task.zig:346-352`](../src/core/task.zig#L346-L352) and [`tests/runtime.zig:14-27`](../tests/runtime.zig#L14-L27).
- Slices require `start <= end <= len`. Slicing, joining and cloning copy
  the selected storage and retain each linked element, so the new container
  owns its references. See [`src/core/task.zig:362-372`](../src/core/task.zig#L362-L372) and [`src/core/task.zig:378-389`](../src/core/task.zig#L378-L389).

Integer division and remainder trap on zero and on the minimum signed word
divided by −1. The JIT emits direct integer division only for
constant divisors other than 0 and −1. Narrowing to `u8` and converting an out-of-range or NaN
float to `i64` also trap. See [`src/core/reduce.zig:628-628`](../src/core/reduce.zig#L628-L628), [`src/core/codegen/emit.zig:277-286`](../src/core/codegen/emit.zig#L277-L286),
[`src/core/task.zig:249-263`](../src/core/task.zig#L249-L263) and [`tests/safety_traps.elu:2-35`](../tests/safety_traps.elu#L2-L35).

### What the memory budget covers

| Resource | Charge or check |
|---|---|
| Guest allocations | Header plus backing capacity. Resizing substitutes the new backing size for the old. Both allocation and resizing also charge one fuel unit per complete 64 bytes of new storage. [`src/core/task.zig:172-189`](../src/core/task.zig#L172-L189), [`src/core/task.zig:217-226`](../src/core/task.zig#L217-L226) |
| Guest stack | 8,192 machine words (64 KiB on these targets). The entry service traps if the frame address is below the stack base plus 32 KiB. This is an entry check, not a guard page. [`src/core/task.zig:102-108`](../src/core/task.zig#L102-L108), [`src/core/codegen/emit.zig:181-185`](../src/core/codegen/emit.zig#L181-L185), [`src/core/task.zig:238-241`](../src/core/task.zig#L238-L241) |
| Child | The parent reserves the child's memory limit, 64 KiB stack and task structure, in addition to the handle. Freeing the handle returns the reservation and remaining child fuel. [`src/core/task.zig:288-310`](../src/core/task.zig#L288-L310), [`src/core/task.zig:205-216`](../src/core/task.zig#L205-L216) |
| Turn log | Each non-root turn charges `@sizeOf(Turn)`. A root task also logs turns, but without that charge. [`src/core/task.zig:81-82`](../src/core/task.zig#L81-L82), [`src/core/task.zig:132-144`](../src/core/task.zig#L132-L144) |

The task limit is not a process limit. Compiler scratch and executable pages
exist before a root task is created. Allocator overhead, temporary space
during reallocation and host callback work are outside the guest accounting.
Bound source and image sizes, the number of turns and wall time at the host.
See [`src/core/task.zig:22-51`](../src/core/task.zig#L22-L51), [`src/core/task.zig:217-226`](../src/core/task.zig#L217-L226) and [`src/core/task.zig:452-459`](../src/core/task.zig#L452-L459).

## Fuel and the r_slice fast path

Fuel belongs to the whole task. A quantum limits one turn. The
[backward sweep](COMPILER.md#fuel-in-the-same-walk) assigns an entry cost
and a separate cost to each loop header. Entry calls the service directly.
The loop's common path uses one register, called `r_slice` here and
`quota` in the encoders. Its memory counterpart is `Task.counter`.
See [`src/core/plan.zig:93-146`](../src/core/plan.zig#L93-L146), [`src/core/codegen/emit.zig:181-207`](../src/core/codegen/emit.zig#L181-L207), [`src/core/task.zig:85-90`](../src/core/task.zig#L85-L90) and [`src/core/task.zig:227-242`](../src/core/task.zig#L227-L242).

| Target | Register | Header operation |
|---|---|---|
| x86_64 | R15 | Subtract, branch to cold code on a nonpositive result. [`src/core/codegen/x64.zig:13-25`](../src/core/codegen/x64.zig#L13-L25) |
| aarch64 | X28 | Subtract with flags, skip the cold jump if positive. [`src/core/codegen/arm64.zig:21-33`](../src/core/codegen/arm64.zig#L21-L33) |
| riscv64 | X27 (s11) | Subtract, skip the cold jump if zero is less than the signed result. [`src/core/codegen/rv64.zig:21-33`](../src/core/codegen/rv64.zig#L21-L33) |

The initial window is `min(fuel, slice, maxInt(i64))`. While the remaining
balance is positive, a loop need not call the runtime to account for each
iteration. Calls synchronize the register with task memory. Services and
final return settle the accumulated debit using
`const spent = t.window() -% t.counter;`. Wrapping subtraction recovers
the full cost even if the last subtraction crossed zero.
See [`src/core/codegen/emit.zig:106-116`](../src/core/codegen/emit.zig#L106-L116), [`src/core/codegen/emit.zig:262-269`](../src/core/codegen/emit.zig#L262-L269), [`src/core/codegen/emit.zig:311-329`](../src/core/codegen/emit.zig#L311-L329), [`src/core/task.zig:117-122`](../src/core/task.zig#L117-L122),
[`src/core/task.zig:145-160`](../src/core/task.zig#L145-L160) and [`src/core/task.zig:227-230`](../src/core/task.zig#L227-L230).

For example, if the window is 3 and a header costs 5, the cold path owes 5.
It pays 3. With fuel left it suspends at the quantum boundary, then pays
the remaining 2 on resumption. With no fuel left it traps instead.
The saved continuation returns *after* the debit, so the header is not
charged twice. Exactly spending a budget need not stop execution until
another charge is due. See [`src/core/task.zig:161-171`](../src/core/task.zig#L161-L171) and [`src/core/codegen/emit.zig:316-321`](../src/core/codegen/emit.zig#L316-L321).

## Authority and children

`[host id value]` requires `id < 64` and the corresponding bit in the task
mask. A denied request traps before reaching the host. The C API can
register a callback only for a granted ID. If a registered request arrives
with time left in the slice, `elu_step` calls it and supplies its result as
the next reply. Otherwise it returns the request. Callbacks run as trusted
host code. See [`src/host/host.zig:2-12`](../src/host/host.zig#L2-L12), [`src/host/host.zig:28-31`](../src/host/host.zig#L28-L31), [`src/core/task.zig:447-459`](../src/core/task.zig#L447-L459) and [`tests/native.c:9-28`](../tests/native.c#L9-L28).

Ordinary CLI tasks start with no host grants. The formatter gets bits 0
and 1 for reading input and writing output. Import resolution happens
separately, **before** task execution: the CLI reads and bundles files.
A capability mask does not restrict the loader. See [`src/main.zig:24-31`](../src/main.zig#L24-L31),
[`src/main.zig:55-60`](../src/main.zig#L55-L60), [`src/host/host.zig:60-65`](../src/host/host.zig#L60-L65) and [`src/host/pkg.zig:27-75`](../src/host/pkg.zig#L27-L75).

`[spawn worker fuel memory auth]` rejects grants outside the parent's
mask, reserves fuel while leaving at least one unit with the parent, and
checks available memory. A task at depth 16 cannot spawn another child.
The child runs only when stepped. Restoring a child from bytes uses the
same parent policy. See [`src/core/task.zig:288-310`](../src/core/task.zig#L288-L310), [`src/core/task.zig:325-332`](../src/core/task.zig#L325-L332) and [`src/core/task.zig:414-425`](../src/core/task.zig#L414-L425).

`host.compile.run` is a distinct operation restricted to the root and
requires bit 63. The host intersects requested grants with the parent's
mask and removes bit 63. It compiles the supplied source on the caller
side of the stack switch, runs a new task, answers yields with zero and
rejects an outstanding host request rather than forwarding it. The child's
fuel does not meter compilation itself. See [`src/host/host.zig:5-27`](../src/host/host.zig#L5-L27), [`src/core/task.zig:145-152`](../src/core/task.zig#L145-L152),
[`src/host/host.zig:32-59`](../src/host/host.zig#L32-L59) and [`tests/runtime.zig:78-91`](../tests/runtime.zig#L78-L91).

## Deterministic ELUI replay

A suspended task has a native stack, but a checkpoint is a recipe for
reaching that suspension again. Version 1 stores these bytes, in order:

| Offset | Contents |
|---|---|
| 0 | Eight bytes: `ELUI`, version byte 1, three zeros |
| 8 | Six little-endian 64-bit words: source length, initial fuel, memory limit, authority, turn count, entry ID |
| 56 | Exact source bundle |
| 56 + source length | One little-endian pair of 64-bit words per turn: quantum, reply |

The size is `56 + src.len + t.log.items.len * 16`. A short output buffer
returns the required size. Code addresses, registers, live heap objects
and callback pointers never enter the image. See [`src/core/task.zig:390-405`](../src/core/task.zig#L390-L405)
and [`src/core/task.zig:460-465`](../src/core/task.zig#L460-L465).

Restore checks framing and policy **before** executing the log. External
restore recompiles the source. Guest restore reuses the parent's program
and requires identical source bytes. Both validate the entry and replay
positive quanta in order. A turn after a terminal result is invalid.
The replay loop calls `t.step(q, reply)`, not the C callback dispatcher.
Historical callback replies therefore replay as data; registrations must
be made again for future requests. See [`src/core/task.zig:406-433`](../src/core/task.zig#L406-L433), [`src/core/task.zig:447-459`](../src/core/task.zig#L447-L459)
and [`tests/yield_spawn.elu:9-15`](../tests/yield_spawn.elu#L9-L15).

Replay assumes matching language semantics, cost rules and resource
conditions. Images contain executable source and potentially sensitive
replies. The format authenticates neither. A host should authenticate
checkpoints and bound replay work before restoring them. The runtime
checks framing and authority, not provenance or the expected result of
each recorded turn. See [`src/core/task.zig:409-433`](../src/core/task.zig#L409-L433).

The local replay test compares state, remaining fuel and re-encoded bytes
at several stops ([`tests/runtime.zig:57-76`](../tests/runtime.zig#L57-L76)). The cross-target fixture yields 13,
saves the image and expects 42 after reply 35 ([`tests/c_abi.c:8-40`](../tests/c_abi.c#L8-L40)).
Comparing bytes checks serialization; resuming on another target checks
execution. Neither establishes equivalence for all programs, floating-point
edge cases or target-dependent stack exhaustion.
