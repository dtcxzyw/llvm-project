# 02 — Operational Semantics

This document defines the abstract machine that gives meaning to the IR of
`01`. The machine is stepwise: it has an explicit configuration, one rule per
instruction form, and a single choice of stack layout per activation. The
machine is the normative definition of the model; the verifier and the
transformations in the later documents are checked against it.

## 2.1 Configurations

A configuration is a tuple `⟨K, μ, ξ, π, ιn⟩`.

- `K` is the call stack of **activations**. An activation is a tuple
  `⟨f, Π, λ, ρ, ιn⟩`, where `f` is the function, `Π` is the placement chosen at
  entry, `λ` maps every range site of the function to the token of its live
  instance or to nothing, `ρ` is the SSA environment, and `ιn` is the program
  point. The placement maps every root site to a half-open extent
  `[lo, hi)`; a renewal site has no entry of its own and uses its operand's
  address.
- `μ` is memory, mapping `(activation, root site, byte offset)` to either a
  byte or `undef`. Heap and global memory are the shared model's and are not
  described further here.
- `ξ` is the exposure map used by `ptrtoint` and `inttoptr`. It maps an
  address to the set of instance tokens that admit accesses to that address,
  together with a snapshot generation, exactly as in `llubi`.
- `π` is the current thread.

A pointer value is a tuple `⟨inv, root, token, off⟩`, where `inv` is the owning
activation, `root` is a root site, `token` is the instance token that admits
accesses (absent for foreign pointers and for wildcard pointers), and `off` is
a constant offset. Freshness belongs to the token; the address is
`Π(root).lo + off`, which is defined for every handle, including handles whose
instance has ended.

## 2.2 Step rules

### R-ENTRY

To enter a function, push an activation and choose `Π` nondeterministically
from all placements that satisfy the five rules of `01` section 1.6. This is
the only address nondeterminism of the model, and it is resolved once per
activation, so every observation in the execution reads the same placement.

### R-LOCAL

For `%p = frame.local T, align A`, where the site is `s`:

1. if `λ(s)` is not empty, the site is being re-entered while an instance is
   live; the verifier rejects this statically, and dynamically it is undefined
   behaviour;
2. create a fresh token `ι` and set `λ(s) := ι`; nothing is written to memory,
   because the model does not reset the bytes of a new lifetime;
3. bind `%p` to `Ptr(⟨f, s, ι, 0⟩)`.

The absence of a memory write is deliberate. A new lifetime that reads bytes
before writing them reads `undef` in the source, and any concrete value that a
shared slot happens to contain is a refinement of `undef`, so no reset is
needed and the instruction has no memory effect.

### R-RENEW

For `%t = frame.local T, align A, renew(%q)` with
`%q = Ptr(⟨f, root, ιq, offq⟩)`:

1. `ιq` must be the live token of its site, that is, `λ` of the owning
   activation must map the site to `ιq`; otherwise the instruction is undefined
   behaviour. The verifier rejects programs in which the parent is not
   definitely live at all uses;
2. create a fresh token `ι` for the renewal site and set `λ` accordingly;
3. bind `%t` to `Ptr(⟨f, root, ι, offq⟩)`, so the renewed lifetime has the
   operand's address and its own provenance.

### R-END

For `frame.end %p` with `%p = Ptr(⟨f, root, ι, off⟩)` belonging to site `s`:

- if `λ(s) = ι`, set `λ(s)` to nothing and also end every live descendant
  renewal of `s`;
- otherwise the end is a no-op, which covers ending an instance twice and
  ending `poison`.

Memory is not touched: ending a scope invalidates accesses, not bytes. The
recursive part is what guarantees that a renewal can never stay live after its
parent has ended.

### R-LOAD and R-STORE

For a pointer `Ptr(⟨inv, root, ι, off⟩, a)`:

- if `ι` is present, the access is admitted exactly when the owning activation,
  which is `inv`, maps the token's site to `ι`, and when the accessed range
  `[off, off+size)` lies inside the token's scope extent;
- if `ι` is absent and the pointer is a foreign pointer, the shared model's
  rules apply;
- if `ι` is absent and the pointer is a wildcard produced by `inttoptr`, the
  access is admitted exactly when `ξ` records an exposed token at `a` that is
  live at the moment of the access.

An admitted load returns the bytes, with unwritten bytes reading `undef`. An
admitted store writes. A load that is not admitted is `poison`, and a store or
an atomic operation that is not admitted is undefined behaviour. Atomic
operations use the same admission test; atomicity itself is the shared model's.

### R-GEP and the pure operations

`getelementptr`, `bitcast`, `ptrtoaddr`, `select`, `phi` and `freeze` are pure.
They preserve the tuple and, for a GEP, add a constant to the offset. They
never consult liveness, so moving an address computation across an opener or an
end is always legal. `freeze` of a `poison` pointer produces some fixed foreign
value.

### R-ICMP

`icmp` compares the integer addresses. Nothing else is consulted, so two
handles of one root site compare by their offsets regardless of whether their
tokens are live, and two handles of different root sites compare by the
placement.

### R-PTRTOINT, R-PTRTOADDR, R-INTTOPTR

`ptrtoint` yields the address and records in `ξ` the tokens that admit that
address at the moment of the exposure: the pointer's own token when it has one,
or the tokens that are live at the exposure when the pointer is an address-only
handle. `ptrtoaddr` yields the same integer and records nothing. `inttoptr`
produces a wildcard pointer whose accesses are admitted exactly when some
recorded token at the address is still live, so an integer exposed while an
object was dead grants no access to the later lifetimes of that object. This is
the rule that closes the `#230810` family.

### R-CALL, R-RET, R-UNWIND, R-SUSPEND, R-LONGJMP

A call pushes a new activation with its own placement; handles passed across
the call keep their owning activation and token, so accesses in the callee are
admitted exactly while the caller's instance is live.

A return ends every instance of the returning activation and releases its
frame. Addresses of dead handles stay defined for address computation.

Unwinding pops activations from the innermost outward. Landing pads in the
catching activation keep their placement and their `λ`, and cleanup code runs
the ends it contains. A scope without an end on a cleanup path widens to the
function exit, which is always sound because it only makes accesses valid for
longer.

A coroutine suspend preserves the placement, the `λ` map, memory and the
exposure map, so a scope that spans a suspend keeps its handle, its address and
its validity across the suspend.

`setjmp` and `longjmp` are handled conservatively and totally. A function that
contains a `returns_twice` call gets a synthetic control-flow edge from every
call instruction, since any call may `longjmp`, to the continuation of every
`returns_twice` call in the function. The scope relation and the verifier are
computed with those edges, so a scope whose opener could be re-entered this way
is rejected and must be widened. In addition, the layout merges nothing across
such a call, because every scope that can be open at the call is treated as
overlapping every scope opened between the `setjmp` and the call.

### R-DYNALLOCA

An `alloca` with a run-time size, an `alloca` outside the entry block, and the
`stacksave` and `stackrestore` region are the shared model. They allocate
storage in the activation's dynamic area, which is disjoint from the static
frame while live, and they carry no scopes, no `distinct` and no renewals.
They participate in no fold except the permanent cross-class fact described in
`04`.

### Remaining forms

The remaining instruction forms do not need separate rules. Atomics use the
load and store admission test. Vectors of pointers are values whose lanes
behave like the scalar case, and no cross-site fold is performed on them.
`memcpy`, `memmove`, `memset`, `memcmp` and similar operations are byte-wise
loads and stores through the pointers they are given. `addrspacecast`, masked
`ptrmask` and `inttoptr` produce foreign values governed by the shared model.
Garbage collector statepoints, `inalloca`, `swifterror` and MSVC exception
handling are out of scope. Inline assembly is an opaque call for the purposes
of address observation and is never folded across.

## 2.3 Undefined behaviour, poison and defined results

| Situation | Result |
| --- | --- |
| Access through a live token, inside the extent | Defined. Bytes that were never written read `undef`. |
| Load through a token whose instance has ended, or through a foreign pointer | `poison` |
| Store or atomic operation through such a pointer | Undefined behaviour |
| Address computation (`gep`, `ptrtoint`, `ptrtoaddr`, `icmp`, `select`) on any handle | Defined; the value is the placement's address |
| `frame.end` on a dead or foreign handle | No-op |
| Re-entering an opener while the site is live | Undefined behaviour; the verifier rejects it statically |
| A renewal whose parent is not live | Undefined behaviour; the verifier rejects it statically |
| A wildcard access with no live exposed token | Undefined behaviour |
| Two observations of one address relation in one execution | Identical, because there is one placement |

## 2.4 The transformation contract

A transformation from program `P` to program `P'` is sound when every
behaviour of `P'` is a behaviour of `P`, where behaviours are the observable
results under all valid placements and all `undef` and wildcard
nondeterminism. The rules below are the concrete obligations implied by this
definition.

### 2.4.1 Folds

A comparison of two pointers that resolve to `(root, constant offset)` is
handled as follows.

1. If both resolve to the same root, the result is decided by the constant
   offsets: equal offsets give equality, different offsets give inequality, and
   the relational predicates compare the offsets. This is pure arithmetic on a
   single contiguous extent and needs no side conditions.
2. If they resolve to different roots and both derived pointers are in bounds
   of their sites, then `icmp eq` folds to `false` exactly when `Overlap` holds
   for the two scopes. The comparison itself observes both sites, so the
   identity rule forces them apart in every placement, and the fold is
   correct in every execution. Conversely, when `Overlap` does not hold, the
   placement may co-locate the sites, so no fold is allowed.
3. If either pointer is out of bounds or one-past-the-end, no fold is
   performed, because the placement's separation protects extents, not the
   bytes adjacent to them.
4. A site marked `distinct` folds `eq` to `false` against every other site, in
   bounds.
5. A comparison against a permanent foreign class, namely a global, a live
   heap allocation with allocation disjointness, or a dynamic allocation,
   folds `eq` to `false` in bounds. Comparisons against `byval` and `sret`
   storage and against other foreign pointers are not folded before inlining.
6. A `poison` operand makes the comparison `poison`. `undef` is the shared
   model's `undef` and contributes no stack fact.
7. Vector comparisons and zero-size comparisons are not folded across sites.

A fold creates no instruction and leaves no state. Read-only analyses may
perform it.

### 2.4.2 Extending a scope

Opening a scope earlier, closing it later, or deleting an end is always sound.
It makes more accesses valid, it can only increase scope overlap, and it never
removes a fact that a fold used.

### 2.4.3 Shrinking a scope

Closing a scope earlier or opening it later is allowed only when both
conditions hold. First, the removed part must contain no access through the
site's handles and no opener or end of a renewal that depends on the site.
Second, the site must be address-unobserved in the current IR: no surviving
`icmp`, `ptrtoint`, `ptrtoaddr`, capturing call, escaping store or return of a
handle. Condition two is exactly the monotonicity rule: removing an overlap of
an observed site could turn a comparison that the language requires to be
`false` into one that may be `true`. Unobserved sites carry no such
requirement, which is why they may be narrowed.

### 2.4.4 Splitting and merging sites

An independent split replaces one site by several sites and is allowed only
when the original site is unobserved and no renewal depends on it. The pieces
are new sites with fresh scopes, and every access of the original is rewritten
to one of the pieces. A merge replaces one root site by another and is allowed
only when both sites are unobserved, have equal constant size, and are not
value-conflicting; accesses are rewritten at the same offsets and the survivor
keeps `distinct` if either site had it. Deleting a site is allowed when it has
no uses at all; deleting an unused opener and end pair is a shrink and needs
the conditions of 2.4.3.

### 2.4.5 Inlining

Inlining clones the callee's sites and scopes, and the cloned scopes live
inside the inlined region. The source program guarantees through the frame
rules that anytime the callee runs, an address in the caller's frame differs
from an address in the callee's frame. That guarantee must survive the merge,
including when the callee obtained a caller address indirectly through memory
or through an integer.

The rule is a reachability closure. If the callee body contains any address
observation of a pointer that is not one of the callee's own sites, then the
inliner extends the scope of every observed caller site over the inlined
region. Extending is always sound, and after the extension every cloned callee
site overlaps every such caller site, so the identity rule preserves the
source's cross-frame inequalities. If the callee contains no such observation,
there was no cross-frame fact to preserve. When an extension would be
unbounded, for example because the site's end sits in a loop, the fallback is
to mark the cloned callee sites that are compared or captured `distinct`,
which is coarser but always sound. Scopes that are live at a return get ends on
the exit paths, and if an end cannot be inserted the scope is widened instead.

### 2.4.6 Other transformations

Cloning a site creates a new identity. Loop unrolling, versioning, block
duplication and similar transformations must therefore preserve the source's
address relations: if the site is observed, the transformation keeps one site
with additional ends or hoists a root and opens a renewal per clone, since a
renewal keeps the address; if the site is unobserved, cloning into independent
sites is allowed.

A pass that changes the storage class of an allocation must preserve the facts
the old class justified. Moving storage out of the frame, for example to a
coroutine frame, adds disjointness facts and is a refinement. Moving storage
into the frame can remove the fact that a foreign address is unrelated to the
frame, so the pass must either mark the resulting site `distinct` or ensure
that the scopes and observations still justify every comparison that was
previously folded.

Outlining and code extraction move sites into a new function. Because
placements are fixed per activation and never change, a frame that was live at
the same time as the caller's frame remains a disjoint extent afterwards, so
outlining adds disjointness facts and is a refinement.

For coroutines, an object whose address lives across a suspend moves to the
coroutine frame and leaves the stack model. Its scopes are rebuilt where the
opener and the accesses land in a single split function, and otherwise they are
dropped and the handle remains the address carrier. For sanitizers, the model
site remains the `frame.local` and the scope is the poison and unpoison region;
a pass may redirect the physical storage, but it may not fabricate a site from
a call result and may not drop a scope silently.

## 2.5 Stability

The following lemmas justify the claim that a fold never needs a witness.

**Lemma 1 (one address state).** The placement is chosen at activation entry
and never changes, so every channel reads the same addresses.

**Lemma 2 (folds are exact facts).** Every fold uses either offset arithmetic
on one root or `Overlap` plus the in-bounds condition. Neither depends on any
state that a later transformation maintains.

**Lemma 3 (sharing is safe).** Suppose two roots are co-located. The value
rule says they do not conflict, so no read through one of them observes a
write through the other. For accesses made through wildcard pointers, the
exposure rule says that while the scope of an observed site is live, no other
site accesses the shared bytes, so a wildcard access reaches only bytes that
the observed site itself wrote, or bytes that the source left `undef`. In both
cases a read can observe a foreign value only where the source would have
read `undef`, which is a refinement.

**Lemma 4 (a fold cannot be contradicted).** Suppose a comparison was folded
using `Overlap`. If any instruction that observes the two sites survives, then
both sites are still observed, and the identity rule still forces them apart,
so the folded value agrees with every surviving observation. If no observation
survives, then no execution can distinguish the folded value from a comparison
result, because there is no channel left through which the two addresses can be
related. A transformation cannot create a new comparison of two existing
pointers: the only decomposition, an `icmp` of a `select`, presupposes the
original comparison, integer re-fusion only re-reads an existing exposure, and
SCEV combines facts that already exist.

**Lemma 5 (inlining preserves cross-frame facts).** The closure rule of 2.4.5
extends every observed caller site over the inlined region, so every cloned
callee site overlaps every caller site whose address the callee could reach,
and the identity rule keeps them apart.

**Lemma 6 (outlining is a refinement).** A frame is a fixed extent, so a frame
that was disjoint from the caller's frame while both were live remains disjoint
afterwards. The target therefore has at least as many disjointness facts as the
source.

## 2.6 Worked traces

### 2.6.1 `#45725`

Two disjoint scopes are compared. If the scopes cannot overlap, the comparison
is not folded and reads the placement, so the direct comparison and any opaque
comparison agree; the program can print `false false` or `true true`, but never
the mixed pair that the old model produced.

### 2.6.2 `#132085`

The two values are live at the same time, so the value rule forces the objects
apart, and the first-use shrink that caused the bug is not part of this model.
The comparison folds to `false` because `Overlap` holds.

### 2.6.3 `#169361`

The overlap that the fold used lives in a later block. If the fold happened,
the comparison observed both sites; if the block is later deleted, the two
sites may have become unobserved, and then no surviving channel relates their
addresses, so the folded value cannot be contradicted. If the scopes still
overlap and an observation survives, the identity rule still forces the
separation.

### 2.6.4 `#131927`

Deleting an empty opener and end pair is a shrink, allowed only for an
unobserved site whose removed part has no accesses. Folds are exact facts of
the older program, and as in 2.6.3 no surviving observation can contradict
them.

### 2.6.5 `#230810`

`ptrtoint` records the tokens that are live at the exposure. When the scope
ends and a new lifetime opens at the same address, the integer still carries
the dead token and admits nothing. `inttoptr(ptrtoint(%p))` works exactly while
`%p`'s instance is live and not afterwards.

### 2.6.6 The inlined self-assignment

The caller's `this` and the inlined temporary are both live at the comparison,
both are observed, and `Overlap` holds, so the identity rule separates them and
the comparison folds to `false`. The inliner writes no constraint; the
out-of-line copy of the comparison, if any, reads the same placement.

### 2.6.7 Declared at the top, filled by two loops

The scopes are the whole block, but neither site is observed and no read
through one of the arrays can observe a write through the other, so the value
rule permits sharing. The layout may therefore co-locate them, and the program
behaves as if the objects were distinct, because there is no observation that
could tell the difference.
