# 05 — Optimizations, Passes and Frontends

This document explains how the model behaves inside the optimizer, which
obligations each class of transformation has, how frontends map their languages
onto the representation, and how the interaction with the areas outside the
model, such as dynamic allocations, coroutines and sanitizers, is defined.

## 5.1 Memory effects of the scope instructions

`frame.local` and `frame.end` are instructions, not calls, and they have no
memory effect at all. Opening a scope creates an instance token; ending a scope
removes it. Neither instruction reads or writes bytes.

This is a deliberate simplification relative to `llvm.lifetime.start`, which
was documented as a store of `undef` and was modelled as a clobber. It is
sound because a new lifetime that reads bytes before writing them reads
`undef` in the source program, and any concrete value that a shared slot
happens to contain is a refinement of `undef`. The practical consequences are
the following.

- Alias analysis and MemorySSA do not need special cases for the scope
  instructions, because there is nothing for them to model beyond ordinary
  loads and stores.
- Dead-store elimination works normally on the accesses; it is not required to
  reason about a reset.
- A load through a handle whose instance has ended is `poison` regardless of
  memory, which is a property of the provenance check and not of the memory
  state.

## 5.2 Alias analysis

For accesses that are defined, that is, accesses through live tokens inside
their extents, alias analysis gives the following answers.

Two accesses through different root sites are `NoAlias`. Suppose they could
conflict. If both are ordinary accesses through handles, the conflict relation
would hold for the two sites, so the value rule would force their extents
apart, and the accesses would not share bytes. If one of them is a wildcard
access through an exposed address, the exposure rule forbids it while the
other site accesses the shared bytes. In either case the accesses cannot
conflict while both are defined, so `NoAlias` is sound and matches what alias
analysis reports for distinct allocas today.

Two accesses through the same root are `MayAlias` and are analysed as ordinary
accesses to one extent. This includes renewals, which share their parent's
root. A `distinct` site is `NoAlias` against everything.

## 5.3 Individual passes

**mem2reg, SROA and LogicalSROA.** Promotion deletes a site together with its
scopes, and it requires the same address-observation precondition as any other
change of identity. Splitting produces new sites with their own scopes, and a
piece never shares a site with another piece. A site with no uses at all may be
deleted by the dedicated cleanup, because no access, no observation and no
renewal depends on it.

**Dead-store elimination.** A store through a site is dead when no read
through the same site can observe it, because a shared site would be separated
from this one whenever a read through the shared site could observe the store,
which is exactly what the conflict relation rules out.

**GVN and NewGVN.** The scope instructions are not defs and not clobbers, so
value numbering and load elimination work on the ordinary memory effects of
the accesses. No special "reset means undef" hook is required, because there is
no reset.

**MemorySSA.** Scope instructions create no memory accesses. Ordinary load and
store accesses form the memory graph, and the sharing rules guarantee that
distinct roots do not alias for defined accesses.

**LICM and loop transformations.** An access may not be moved out of its
scope, because that would turn a defined access into `poison` or undefined
behaviour. Address computations move freely. Cloning a site, for example while
unrolling, creates a new identity, so a transformation that duplicates an
observed site must keep one site with additional ends or hoist a root and open
a renewal per clone; if the site is unobserved, cloning into independent sites
is allowed.

**MemCpyOpt.** Extending a scope is always sound. Shrinking requires the two
conditions of `02` section 2.4.3. A copy elimination that needs a lifetime at a
call site opens a renewal rather than reusing an unrelated scope.

**Inliner.** The rule is in `02` section 2.4.5 and its implementation in `03`
section 3.4.

**Code extraction, outlining, hot-cold splitting.** Extracted sites live in the
new function, handles passed across the boundary become foreign arguments, and
because frames are fixed extents the transformation adds disjointness facts, so
it is a refinement.

**CoroSplit.** An object whose address lives across a suspend moves to the
coroutine frame and leaves the stack model; it becomes a heap-like allocation
with allocation disjointness. Scopes are rebuilt where the opener and the
accesses land in one split function and are dropped otherwise, in which case
the handle remains the address carrier. A scope must not be left spanning two
split functions.

**Sanitizers.** The scope is the poison and unpoison region. ASan, HWASan,
MSan and memory tagging bracket the scope instructions with their
instrumentation of the extent, and the `#157852` convention, that a dead load
is `poison` and that trapping on it is an implementation choice, is unchanged.

**SelectionDAG, FastISel and GlobalISel.** Sites become frame indices. The
scope instructions produce no code, except for the optional sanitizer
instrumentation. The layout replaces `StackColoring`.

## 5.4 Dynamic allocations and promotion

Dynamic allocations, meaning `alloca` with a run-time size, `alloca` outside
the entry block, and the `stacksave` and `stackrestore` region, stay in the
shared model. They carry no scopes, no `distinct` and no renewals, they are
disjoint from the static frame while live, and they are never merged and never
folded, except for the permanent cross-class fact against frame sites.

Such an allocation may be promoted to a site only when per-instance address
identity is not observable. If the address is never observed, or if it is
observed only within a single instance and no two instances are ever compared,
the promotion gives the allocation explicit scopes at the former allocation
points. If the address can be observed across instances, for example because
the address is stored in a container, the promotion is not allowed and the
allocation stays dynamic.

## 5.5 Frontends

**What a frontend emits.** For a local with a scope, the frontend emits one
`frame.local` at the start of the scope and one `frame.end` on each exit path.
It emits the honest language lifetime and does not need to narrow anything,
because the model derives value liveness and observability itself. A refresh,
in the Rust sense, is a new site if the address may change, or a renewal if the
address must stay the same. Placement new and union members are renewals,
optionally of a constant GEP. Objects whose address must be unique for the
whole activation, such as garbage collector roots, carry `distinct`.

**Range precision.** A scope is the semantic fact, and the frontend may end a
scope early only when the site is unobserved and the language imposes no
distinctness at the removed points. The safe default for an observed local is
its lexical scope. This mirrors the compiler rule that a scope of an observed
site is never shrunk.

**C and C++.** Address-taken locals get one site per lexical scope; full
expressions get their own sites; declarations that `goto` can bypass get the
whole-object scope, which is the same suppression that clang implements today
as `PR28267`, expressed as a scope instead of a missing marker. Exception
cleanup paths carry ends. `sret`, `sret`-like return slots and `byval`
arguments are foreign storage seen from the callee. Placement new and access
to union members use renewals. The C rules that an object's address is
constant during its lifetime and that pointers to dead objects are
indeterminate are exactly the model's behaviour: stable addresses, defined
address arithmetic, and no fold for comparisons whose scopes have ended.

**Rust.** `StorageLive` and `StorageDead` map to scope openers and ends. A
refresh is a new site or a renewal, depending on whether the address must stay
stable. `ptr::eq` on live locals is decided by the placement, and comparisons
of dangling pointers are not folded, which matches Rust's requirement that
every comparison have a coherent answer.

**Julia.** Garbage-collected frame liveness maps to use-region scopes, and
roots that must never merge carry `distinct`.

**Swift and Objective-C.** ARC cleanups are exit paths with ends, and
temporaries get sites.

**`structured.alloca`, `parallel_alloca` and MLIR `alloca_scope`.** A
structured allocation is expressed as a site whose type gives the opaque
layout. Interior access stays `structured.gep`, and renewals work at the base
or at statically known offsets. Lanes of a parallel allocation are sites, and
a lane that must be unique carries `distinct`. An MLIR alloca scope lowers to
one site per allocation plus scopes at the scope boundaries.

## 5.6 The pass port list

Everything that handles `alloca` must understand `frame.local`, and everything
that inspects `llvm.lifetime` loses its task, because the new representation
has no markers. The exhaustive inventory of lifetime-related sites compiled for
an earlier variant of this work, `work/review/frame-memory-effects.md`, remains
a useful map of which passes touch stack locals, but the intrinsic attribute
modelling, the marker pairing and the constraint bookkeeping listed there do
not apply. The classes that must be ported are the following.

- Instruction plumbing: the verifier, the parser and printer, bitcode, the
  instruction builder, the instruction class, `Local.cpp`, `CloneFunction`
  including operand remapping, LCSSA, `PredicateInfo`, and `SimplifyCFG`,
  which must not delete a scope instruction while its handle is used.
- Promotion and splitting: `PromoteMemoryToRegister`, `SROA`, `LogicalSROA`
  and the alloca rewrites in `InstCombine`.
- Memory optimizations: dead-store elimination, GVN and NewGVN, LICM,
  `MemCpyOpt` and the MemorySSA builders.
- Motion and cloning: the inliner, loop transforms, `JumpThreading`,
  `CodeExtractor`, hot-cold splitting, partial inlining, tail recursion
  elimination, `LowerMatrixIntrinsics`, `InferAddressSpaces` and
  `CodeGenPrepare`.
- Frame selection: `StackColoring`, which is replaced by the layout,
  `StackLifetime`, which is replaced by the scope queries, `CoroSplit` and
  `CoroFrame`, `SafeStack`, ASan, HWASan, MSan, memory tagging and the stack
  size section.
- Frontends and the upgrade path: clang, rustc, Julia, Swift and
  `frame-upgrade`.

No pass needs a fold emitter, a constraint canonicalizer or an access-handle
auditor, because those obligations do not exist in this design.
