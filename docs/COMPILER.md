# How Elu compiles a function

Consider the write in [`bench/byte_writes.elu:1-9`](../bench/byte_writes.elu#L1-L9):

```elu
[while [< i 65536]
  [put data i [& i 255]]
  [set sum [+ sum [get data i]]]
  [set i [+ i 1]]]
```

Can the compiler emit a byte store here? It needs the buffer length, the range
of `i`, a byte-sized value and evidence that no other owner needs the old
buffer. The first three facts come from definitions. The last depends on later
uses. That is why the compiler works in both directions.

## One tape, three sweeps

1. **Forward reduction** turns source expressions into typed definitions.
2. **Backward planning** propagates demand from uses to definitions and prices
   each path.
3. **Forward emission** assigns locations and writes native instructions.

A separate linear verification walk sits between reduction and planning.
The order is explicit: `const t = try r.reduce(id);`, `try r.verify();`,
then `try P.plan(&plan, Target);`. In check mode there is no emitter, so
the function returns immediately after verification. The tape is cleared
when the function finishes. See [`src/core/codegen/emit.zig:138-158`](../src/core/codegen/emit.zig#L138-L158) and [`src/core/task.zig:29-35`](../src/core/task.zig#L29-L35).

### Before the sweeps: the bookmark index

The parser records one **8-byte** item per atom or opening bracket:
`pub const Item = packed struct { pos: u32, next: u32 };`. The byte offset
points into the original UTF-8 source. The index `next` skips the entire
expression. On a closing bracket the parser patches the opening item's
`next`; the closing bracket takes no slot. The parser checks escapes and
caps nesting at 256. See [`src/core/syntax.zig:3-3`](../src/core/syntax.zig#L3-L3), [`src/core/syntax.zig:55-79`](../src/core/syntax.zig#L55-L79), [`src/core/syntax.zig:94-126`](../src/core/syntax.zig#L94-L126)
and the size and depth checks in [`tests/leaf.zig:25-38`](../tests/leaf.zig#L25-L38).

For `[+ [* x 2] y]`, the items in order are `[`, `+`, `[`, `*`, `x`, `2`,
`y`. Item 2 points past the product to item 6. Walking siblings therefore
needs neither a tree nor an array of child IDs. See [`src/core/syntax.zig:49-54`](../src/core/syntax.zig#L49-L54) and
[`src/core/syntax.zig:88-93`](../src/core/syntax.zig#L88-L93).

Declaration indexing also records which names a loop may mutate or reference.
Each name hashes to one bit. The scan updates every enclosing loop, so a use
in a nested body can affect an outer header. Collisions can introduce extra
phis. The reducer reads the mutation and alias masks; the verifier does
**not** take a mask as proof of a safe address. See [`src/core/syntax.zig:5-20`](../src/core/syntax.zig#L5-L20),
[`src/core/syntax.zig:151-175`](../src/core/syntax.zig#L151-L175), [`src/core/reduce.zig:353-364`](../src/core/reduce.zig#L353-L364) and [`tests/leaf.zig:106-121`](../tests/leaf.zig#L106-L121).

### The Residual Tape

A tape index names a definition or control point in one function. Each
**20-byte** slot holds an opcode and flags (one byte each), a 16-bit `reg`,
six 16-bit argument words, a 16-bit `last_use` and a 16-bit `aux`.
Constants pack their bits into four argument words. `operands()` excludes
constants and header metadata from the use graph. See [`src/core/reduce.zig:27-49`](../src/core/reduce.zig#L27-L49)
and [`tests/leaf.zig:4-10`](../tests/leaf.zig#L4-L10).

| Field | During reduction and verification | During planning and emission |
|---|---|---|
| `reg` | Interned type ID | First demand marks it `65535`; emission writes the location |
| `last_use` | Definition's loop depth | Last use, extended to a latch when necessary |
| `args` and `aux` | Inputs, immediate data, branch targets or operation-specific metadata | Also carry header debits and selected phi locations |

The fields change meaning only after their previous consumers have run.
See [`src/core/reduce.zig:234-245`](../src/core/reduce.zig#L234-L245), [`src/core/reduce.zig:565-576`](../src/core/reduce.zig#L565-L576), [`src/core/plan.zig:31-39`](../src/core/plan.zig#L31-L39), [`src/core/plan.zig:131-138`](../src/core/plan.zig#L131-L138)
and [`src/core/codegen/emit.zig:172-201`](../src/core/codegen/emit.zig#L172-L201).

## 1. Forward reduction

The module interns shapes by kind, ordered field types and result type.
Two aliases for the same shape therefore compare by ID. Function signatures
exist before bodies are reduced, so calls can refer forward. `checkOp`
checks argument types, result types, field positions and sequence element
types both when building a slot and when verifying it. See [`src/core/reduce.zig:81-119`](../src/core/reduce.zig#L81-L119),
[`src/core/reduce.zig:120-175`](../src/core/reduce.zig#L120-L175), [`src/core/reduce.zig:179-245`](../src/core/reduce.zig#L179-L245) and [`src/core/reduce.zig:571-576`](../src/core/reduce.zig#L571-L576).

A local stores the current definition ID. Assignment records the old ID and
changes the binding, not the previous definition. On lexical exit the reducer
removes local declarations and keeps changes to enclosing bindings.
For `if` and `match`, it undoes one arm's changes before reducing the other.
Where two surviving definitions differ, a **phi** names the value arriving
on each edge. A returning arm contributes no value to the join. An `if`
between two eligible scalar locals can use a select instead.
See [`src/core/reduce.zig:285-308`](../src/core/reduce.zig#L285-L308) and [`src/core/reduce.zig:309-352`](../src/core/reduce.zig#L309-L352).

A loop needs its phis *before* the condition. The reducer gives each one an
initial input and fills in the back-edge input after reducing the body.
In the example, the condition reads the current `i`; the latch supplies
`i + 1`. This constructs SSA directly, without a later renaming pass.
`put` and `pop` also replace a binding. A separate `removed` slot exposes
the element returned by `pop`. See [`src/core/reduce.zig:353-378`](../src/core/reduce.zig#L353-L378) and [`src/core/reduce.zig:461-479`](../src/core/reduce.zig#L461-L479).

Nested functions reduce on their own tapes while the parent is paused.
A failed local lookup asks the parent for a definition. The first use assigns
that definition a typed capture slot; further uses can reuse the slot.
The parent emits a closure and initializes its fields. The implementation
allows six explicit arguments, up to six operands in a node constructor and
eight captures. See [`src/core/reduce.zig:120-144`](../src/core/reduce.zig#L120-L144), [`src/core/reduce.zig:274-284`](../src/core/reduce.zig#L274-L284), [`src/core/reduce.zig:402-413`](../src/core/reduce.zig#L402-L413),
[`src/core/reduce.zig:451-462`](../src/core/reduce.zig#L451-L462) and [`src/core/task.zig:276-287`](../src/core/task.zig#L276-L287).

## Verification: what counts as a witness?

The verifier walks the completed tape, checks operand order and types, and
matches branches, jumps, merges and loop latches with a region stack. The
second phi input is the exception to the ordinary backward-reference rule.
The verifier checks phi placement and input bounds and tracks which paths
return. It shares `checkOp` with reduction. It does not verify machine code,
recount fuel or prove the planner's ownership decisions. See [`src/core/reduce.zig:557-627`](../src/core/reduce.zig#L557-L627)
and [`src/core/reduce.zig:641-644`](../src/core/reduce.zig#L641-L644).

For a direct access the witness is a chain of definitions on the tape:

1. The length analysis finds a lower bound from an allocation, literal or
   join. A `put` cannot shorten a sequence. Following a loop phi requires
   checking that the back edge preserves that bound. See [`src/core/reduce.zig:534-556`](../src/core/reduce.zig#L534-L556).
2. The range analysis recognizes a guarded induction variable, its initial
   range and a positive constant step that cannot wrap on the final increment.
   It also handles selected sums, differences, products and masks.
   In the example the guard gives `0..65535`, and `& 255` gives `0..255`.
   See [`src/core/reduce.zig:501-533`](../src/core/reduce.zig#L501-L533).
3. The maximum index must be **strictly less** than the lower bound on
   length. Appending at exactly the length still needs the runtime.
   Direct operations require a general-purpose scalar and byte stores need
   the value proof too. An unsupported expression stays checked. A slot
   already marked unchecked without proof fails with `error.UnsafeAccess`.
   See [`src/core/reduce.zig:628-639`](../src/core/reduce.zig#L628-L639) and [`tests/leaf.zig:11-23`](../tests/leaf.zig#L11-L23).

The walk uses bounded searches, not a general solver. The access checks
start with depth 6 for ranges and 8 for lengths; preservation uses 10.
A large step can invalidate the proof even when the first index is safe.
See [`src/core/reduce.zig:622-637`](../src/core/reduce.zig#L622-L637) and [`tests/leaf.zig:45-59`](../tests/leaf.zig#L45-L59).

## 2. Backward planning

First demand fixes a value's last use. A definition outside a loop that is
needed inside it must survive the latch, not just the first iteration.
The planner skips unused operations on its pure list, but keeps operations
that could trap or have effects. It also recognizes adjacent comparison and
branch pairs, target immediates and positions where calls or fixed registers
constrain allocation. See [`src/core/plan.zig:31-39`](../src/core/plan.zig#L31-L39), [`src/core/plan.zig:63-92`](../src/core/plan.zig#L63-L92), [`src/core/plan.zig:124-129`](../src/core/plan.zig#L124-L129)
and [`src/core/plan.zig:146-165`](../src/core/plan.zig#L146-L165).

### Perceus ownership on edges

An object use either takes ownership or borrows. The backward live set
answers one question: does a later use still need an owner?

| Current use | Needed later | Last use |
|---|---|---|
| Takes ownership | Retain before transfer and clear uniqueness | Transfer the existing reference |
| Borrows | No change | Release after the borrow |

Thus a last-use return can pass the existing reference, while passing an
object to a consuming call and then reading it requires another reference.
The planner also drops unused owned results. See [`src/core/plan.zig:31-47`](../src/core/plan.zig#L31-L47),
[`src/core/plan.zig:86-91`](../src/core/plan.zig#L86-L91) and [`src/core/plan.zig:147-155`](../src/core/plan.zig#L147-L155).

Phi inputs consume on their own predecessor edges. If only one branch needs
an object, the other must drop it. `combine` records that asymmetric drop
while merging live sets. The emitter places the actions on the corresponding
paths. This is the conservation rule: every owned reference must be transferred
or released on the path taken. It is tested on returning arms and captured
values, not independently proved for every program. See [`src/core/plan.zig:48-62`](../src/core/plan.zig#L48-L62),
[`src/core/plan.zig:93-123`](../src/core/plan.zig#L93-L123), [`src/core/codegen/emit.zig:117-132`](../src/core/codegen/emit.zig#L117-L132), [`src/core/codegen/emit.zig:209-235`](../src/core/codegen/emit.zig#L209-L235), [`src/core/codegen/emit.zig:305-307`](../src/core/codegen/emit.zig#L305-L307)
and [`tests/runtime.zig:29-55`](../tests/runtime.zig#L29-L55).

### Fuel in the same walk

The planner counts retained operations, skipping phis and eliminated work.
A return resets the suffix cost. A branch adds the heavier arm to the common
tail: `w = frame.tail + @max(frame.arm, w);`. A loop saves the cost after
the loop, computes a header debit for its own region, then resumes counting
the outer path. Entry and loop headers store `w + 1` in `args[0]`.
This prices a path conservatively, not by elapsed time or instruction count.
See [`src/core/plan.zig:63-107`](../src/core/plan.zig#L63-L107) and [`src/core/plan.zig:109-146`](../src/core/plan.zig#L109-L146).

## 3. Forward native emission

The allocator tries a short-lived scratch register if the interval ends
before the next event. Otherwise it searches the appropriate GP or FP bank,
then reuses expired spill slots before growing the frame. It rejects growth
at the 12,288-byte frame threshold. A compatible scalar update immediately
before a latch can reuse its phi's register. See [`src/core/codegen/emit.zig:13-49`](../src/core/codegen/emit.zig#L13-L49) and
[`src/core/codegen/emit.zig:157-178`](../src/core/codegen/emit.zig#L157-L178).

At a join, moves are logically simultaneous. For `a ← b, b ← a`, executing
the first move directly would destroy the old `a`. The resolver emits a move
whose destination nobody still reads. If all remaining moves form cycles,
it saves one source in scratch word 4 and redirects its readers. Phi edges
and outgoing arguments use the same resolver. See [`src/core/codegen/emit.zig:74-104`](../src/core/codegen/emit.zig#L74-L104),
[`src/core/codegen/emit.zig:125-133`](../src/core/codegen/emit.zig#L125-L133) and [`src/core/codegen/emit.zig:247-270`](../src/core/codegen/emit.zig#L247-L270).

The emitter rechecks uniqueness after planning. Only an unchanged buffer
or an eligible unique direct update can keep its data pointer across the
loop. A proven load can use that pointer; a store also needs a unique
owner. Otherwise the runtime handles checks, copying and growth.
See [`src/core/codegen/emit.zig:188-207`](../src/core/codegen/emit.zig#L188-L207) and [`src/core/codegen/emit.zig:277-303`](../src/core/codegen/emit.zig#L277-L303).

The [budget register](SAFETY.md#fuel-and-the-r_slice-fast-path) is debited
before every condition, including the final false one. Each cold branch
leads to an out-of-line service call and resumes **after** the subtraction.
The emitter patches direct calls to final offsets before code publication.
Only code, source, literals and entry metadata need to survive in the program.
See [`src/core/codegen/emit.zig:59-73`](../src/core/codegen/emit.zig#L59-L73), [`src/core/codegen/emit.zig:203-207`](../src/core/codegen/emit.zig#L203-L207), [`src/core/codegen/emit.zig:310-330`](../src/core/codegen/emit.zig#L310-L330) and [`src/core/task.zig:14-51`](../src/core/task.zig#L14-L51).

The hot-loop regression checks proof flags for byte writes, Levenshtein and
matrix multiplication. On x86-64 it also scans emitted bytes for loop
back edges, the cold budget branch and calls into the stub region. This is
a targeted check, not a disassembler or a test of the other encoders.
See [`tests/leaf.zig:61-104`](../tests/leaf.zig#L61-L104).
