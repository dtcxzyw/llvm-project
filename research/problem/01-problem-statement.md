# 01 — Problem Statement

This document states the problem precisely. It is written so that a reader who
has never seen the issue can reconstruct the contradiction from first
principles, and so that candidate designs can be checked against it.

## 1.1 The three assumptions

LLVM IR as documented and implemented makes three assumptions that are each
individually useful, but jointly inconsistent.

### A1 — Address uniqueness of live allocations

Distinct allocations that are simultaneously live and observable have distinct
addresses. Operationally: `icmp eq` of two such pointers folds to `false`, and
`ptrtoint` values differ.

Status: **used by optimizations but not stated in LangRef.**

- `llvm/lib/Analysis/InstructionSimplify.cpp`, `haveNonOverlappingStorage()`:
  two distinct `alloca`s (and alloca vs. global) are assumed to have
  non-overlapping storage, unconditionally:
  > "Different non-empty allocations that exist at the same time have
  > different addresses (if the program can tell)."
  …and then, without checking any lifetime information:
  > "So, we'll assume that two non-empty allocas have different addresses
  > for now."
- `llvm/lib/Transforms/InstCombine/InstCombineCompares.cpp`,
  `foldAllocaCmp()`: if an alloca does not escape except through equality
  comparisons, every such comparison that uses the alloca in only one operand
  is folded to "not equal". The consistency of the fold comes from folding
  *all* such comparisons in one go (the "single-comparison-use condition").
- C and C++ require distinct live objects to compare unequal
  (C11 6.5.9p7; C++ [expr.eq]); Rust's operational model says the same
  (UCG#206: "non-zero-sized allocated objects with overlapping lifetimes must
  have different addresses", modulo zero-sized types and `unnamed_addr`
  merging of constants/statics).
- Alive2 implements this via block IDs: two live blocks have disjoint storage.

Why it is desirable: `if (&s == this)` self-assignment checks, pointer-keyed
hash sets (`HashSet<*mut T>`), sentinel values, and generic C++ code all depend
on being able to prove two live objects distinct. Without A1, `icmp` of two
allocas can never be folded, which measured as a significant regression in
llvm-test-suite (see §1.4).

### A2 — Storage reuse for non-overlapping lifetimes

The storage of allocations whose lifetimes/uses do not overlap may be reused
(i.e. they may have the same address at run time). This is the entire reason
`llvm.lifetime.start/end` exists.

Status: **implemented by the code generator; only loosely described.**

- `llvm/lib/CodeGen/StackColoring.cpp` merges stack slots whose live ranges are
  disjoint. It documents its own reading of the intrinsics ("The effect of these
  intrinsics seems to be as follows (maybe I should specify this in the
  reference?)").
- The pass defaults to `stackcoloring-lifetime-start-on-first-use=true`
  (since 2016, D18827): the live range *starts at the first use*, not at the
  `lifetime.start` marker, because marker positions are too coarse.
- The middle end uses lifetime markers for the same purpose at the IR level:
  DSE treats `lifetime.end` as a memory terminator (stores before it are dead),
  SROA and MemCpyOpt reason about marker regions, the inliner creates new
  overlapping lifetimes.
- Frontends rely on it for stack size: without reuse, inlining multiplies stack
  frames (the original motivation, #3733, 2009).

Why it is desirable: without it, large locals in inlined functions and loop
bodies make stack usage proportional to the *sum* of all allocations instead of
the maximum live set; GCC's `-fstack-reuse` (default `all`) does the same.

### A3 — Address-only pointer comparison and integer semantics

`icmp` on pointers compares the *address bits*; `ptrtoint` produces an ordinary
integer and integer arithmetic on those integers is consistent, deterministic
and independent of provenance.

Status: **stated in LangRef (2026 wording).**

- LangRef `icmp`: "If the operands are pointer typed, the address bits of the
  pointers are compared as if they were integers. Non-address bits or external
  state are not compared. That is, `icmp` on pointers is equivalent to `icmp`
  on the `ptrtoaddr` of the pointers."
- LangRef `ptrtoint`: the result is the address as an integer (captures address
  and provenance); extra bits from pointer authentication are specified
  separately since the `ptrtoaddr` introduction.
- The `Object Lifetime` section states that `ptrtoint`, `getelementptr` and
  `icmp` are allowed on dead objects and "return a valid result" (loads from
  dead stack objects were changed to return `poison` in 2025, see §2.4).

Why it is desirable: it is what the C/C++/Rust specifications and users expect
in the integer domain. Rust's `usize` cast of a pointer is specified as an
ordinary integer; C's `uintptr_t` likewise. `rust#107975` and LLVM #43687
document that this is *unambiguous* and *must* be consistent, independent of
pointer provenance.

## 1.2 The contradiction

Given A1+A2+A3, consider:

```c
int f(void) {
  uintptr_t u, v;
  { int x[2]; u = (uintptr_t)x; }   // x dies here
  { int y[2]; v = (uintptr_t)y; }   // y dies here
  return (u == v) && (u - v == 0);  // observed: 1 in practice
}
```

Because the two arrays have disjoint lifetimes, A2 lets `y` reuse `x`'s stack
slot, so `u == v` being true is the natural run-time result. But if the compiler
chooses to compare *pointers* to `x` and `y` while both are live (e.g. because
the code was reordered or because the program uses the addresses before the
scopes end), A1 says they must be unequal. The two rules disagree about the
same pair of objects, and because A3 forbids provenance-dependent arithmetic,
the disagreement is observable as an integer-level inconsistency:

- `u - v` is folded/run as `0`, but `u == v` can be folded to `false` (or vice
  versa), depending on which pass sees which form;
- two loads of the same integer can be folded differently at different program
  points (e.g. after a `black_box`, an opaque call, or a `println!`), so the
  "same integer" compares unequal once and equal the next time;
- a single comparison folded once to `false` while surviving another copy in a
  non-inlined callee can produce `f(true); f(false);` from a program that can
  only produce `f(true); f(true);` or `f(false); f(false);` (the #45725
  example).

The following is the minimal IR shape (from #45725): two allocas with disjoint
lifetime ranges; `InstSimplify` folds the direct `icmp eq` to `false` because
of A1, while the inlined copy of `compare()` is not simplified; meanwhile stack
coloring may place the allocas at the same address (A2). Any execution where
they have the same address must then observe two different results for "the
same comparison".

## 1.3 Why this is a semantic hole, not a pass bug

1. **LangRef does not define allocation identity or address reuse.** There is
   no sentence stating that distinct live allocations have distinct addresses,
   and no sentence stating when two allocations may have the same address. The
   `Pointer Aliasing` section only constrains which pointers may *access* which
   ranges (`based on`), and explicitly does not constrain `icmp`/`ptrtoint`.
   The only related sentence, for `alloca`, is: "Allocating zero bytes is legal,
   but the returned pointer may not be unique" — which only makes sense if
   non-zero allocations *are* normally unique, but this is never stated.

2. **Lifetime intrinsics are dynamic, control-flow-sensitive, and
   unverifiable.** The verifier only checks that the operand is an `alloca` (or
   `poison`). It does not check nesting, dominance, or that `start`/`end` pairs
   are balanced. Under `stackcoloring-lifetime-start-on-first-use` the backend
   ignores `lifetime.start` for the start of the live range. Frontends cannot
   always produce well-nested markers (jumping into a scope over its
   `lifetime.start` is legal C, #28641; computed goto can require a quadratic
   number of markers). Inlining creates new overlapping lifetimes (#132085).

3. **The markers are simultaneously load-bearing and optimizable.** Because
   the markers are ordinary calls on ordinary values:
   - they can be moved and deleted: `InstCombine` deletes empty start/end pairs
     (#131927, **still live**: `removeTriviallyEmptyRange` has no captured
     escape hatch in this checkout); GVN operand rewriting to a different
     alloca (#151785) and JumpThreading PHIs of lifetimes (#167733) were
     **fixed** by restoring/dropping markers; SimplifyCFG load speculation
     across markers (#141892) was **resolved by the poison-load
     specification** (speculated loads are legal because the load is poison
     outside the lifetime); the LICM store-promotion case (#51838) could not
     be reproduced from a defined program in this checkout (see `03` C4);
     GVN PRE above `lifetime.start` (#194940, #132952) is **fixed** (MDA now
     treats the markers as clobbers; verified in
     `reproducers/ir/21-gvn-hoist-194940.ll`).
   - they can be hidden from consumers: the backend resolves the pointer
     through `GetUnderlyingObjects` with a depth limit, so deeply cast pointers
     silently lose markers (#16467); passes that clone code can introduce
     multiple marker pairs on one alloca (the "degenerate" slot case in
     `StackColoring.cpp`).
   - optimizations that are legal under the documented "access is UB outside
     lifetime" reading are illegal under the backend's "live range starts at
     first use" reading, and vice versa.

4. **"Overlapping lifetimes" does not currently imply "distinct addresses"
   even in theory.** There is no IR statement that connects the *dynamic* set
   of live lifetimes at a program point to the address identity of the objects.
   The InstSimplify comment says "exist at the same time have different
   addresses (if the program can tell)", but nothing in the IR expresses
   "at the same time" for the backend, and the backend deliberately ignores
   marker positions. Alive2 had to invent a model (allocate at
   `lifetime.start`, block IDs, distinct live blocks are disjoint, comparison
   of non-overlapping-lifetime blocks may be non-deterministic) to check
   anything at all; Miri deliberately implements a *different* model (each
   `StorageLive` creates a fresh allocation with a fresh address, so the same
   local gets a new address each time it becomes live); see `02`.
   A specification that two different verification tools read differently and
   that a third implementation (the backend) contradicts outright is a semantic
   hole.

5. **The "as-if" rule cannot rescue the current model, because lifetimes are
   not a runtime property of the program text but a function of which code
   runs.** #169361: two allocations have disjoint lifetimes except on a path
   that can only be taken if the two allocations were already observed to be
   equal (impossible under A1). Removing the dead path changes whether
   lifetimes overlap, which changes whether the allocations may share storage,
   which changes the address values. So a "dead" path is observable through
   address identity: the semantics of the program depend on code that never
   executes.

6. **No pass-local fix exists.** Restricting the fold to "overlapping
   lifetimes" requires reasoning about dynamic, path-dependent liveness; two
   examples in rust#107975 (2023-02-22) show that the criterion is neither
   decidable with a simple check nor stable under optimization: Ralf Jung's
   `if (C) { ... } else { ... }` program has the overlapping/non-overlapping
   relation differ per path, so a fold would have to prove which branch was
   taken; nikic's empty-pair sequence shows that even "both live at the
   comparison point" can be consumed by a later optimization — after the fold
   is justified, InstCombine removes the then-empty `start(B); end(B)` pair,
   the lifetimes become disjoint, and the storage may legally be reused.
   Disabling coloring loses stack size and breaks the purpose of the markers;
   disabling the fold loses real optimizations measured in llvm-test-suite
   (see §1.4) and still leaves the stack coloring / pointer comparison
   inconsistency for the remaining (non-folded) comparisons.

## 1.4 Why the "obvious" fixes do not work

This subsection records the concrete evidence collected in the issue threads,
because it is the strongest evidence that the problem is genuinely hard.

- **"Just remove the disjoint-alloca assumption."** nikic (rust#107975,
  2023-02-22): "even after strengthening our unescaped alloca folds, simply
  removing the disjoint alloca assumption does result in significant
  optimization regressions. In llvm-test-suite, the key comparison not being
  optimized away is
  `MultiSource/Benchmarks/7zip/CPP/Common/MyString.h#L250`" — that line is the
  C++ self-assignment check `if (&s == this) return *this;`, where `this` is an
  alloca or an `sret` argument. "C++ is in the wonderful position where `sret`
  arguments are not always `nocapture` due to NRVO, and at the same time it's
  not possible to infer the attribute from the function body due to potential
  derefinement of `linkonce_odr` linkage."

- **"Just make the fold lifetime-aware."** **Ralf Jung's** path-dependence
  example (rust#107975, 2023-02-22; not nikic's and not in #45725):

  ```llvm
  if (C) { start(A); end(A); start(B); end(B); } else { start(A); start(B); end(A); end(B); }
  A == B
  ```

  the two allocations are simultaneously live only on the second path, so a
  fold would have to prove which path was taken before the comparison.
  **nikic's own counterexample** (same thread, later the same day) shows the
  criterion is also unstable: a comparison justified while `A` and `B` are
  both live becomes invalid once InstCombine removes the now-empty
  `start(B); end(B)` pair, because the lifetimes become disjoint and may then
  share storage. Both sequences are executable in this checkout:
  `reproducers/ir/10` deletes the only overlapping path through
  `llvm.assume`, `reproducers/ir/09` deletes the overlapping prefix pair.

- **"Fold only when neither alloca has lifetime markers."** This keeps more
  optimization than removing the fold (C++ locals usually have markers, so
  the 7zip-style fold is lost either way), but it is still unsound for
  dynamic allocas: with `stacksave`/`stackrestore`, two marker-free allocas
  in different blocks share an address at run time while the fold says they
  are unequal (verified: `reproducers/ir/22-stackrestore-dynamic.ll`, `lli`
  exits 1 on the unfolded program and 0 on the folded program). The
  InstSimplify comment acknowledges exactly this hole ("if there's an
  @llvm.stackrestore dynamically in between two allocas, they may have the
  same address") and any local predicate must therefore also exclude
  `stacksave`/`stackrestore` and non-entry allocas — while still not
  regaining the measured 7zip fold.

- **"Emit markers in a canonical, balanced form and verify it."** Requires
  frontends to insert control flow for jumps over initializers (#28641) and to
  close lifetimes on all exits; inlining must then be taught to split/merge
  lifetimes (rust#107975, tmiasko's analysis; UCG#129 notes that requiring
  `StorageLive` on an already-live local to be illegal is "problematic for
  inlining", because a callee in a loop may return with locals still live).
  It also does not help against the backend's `lifetime-start-on-first-use`.

- **"Use Miri/Alive2-style operational semantics."** Alive2 allocates at
  `lifetime.start` and never moves the address except for fresh blocks; Miri
  creates a fresh block per `StorageLive` and therefore can change the address
  between two live periods of the same local. Both are legitimate readings;
  they disagree with each other and with the backend. Alive2 had a bug in this
  area that nikic explicitly distrusts ("I would not blindly trust alive2
  output. I've encountered many bugs it has in this particular area.").

- **"Insert explicit lifetime markers to prove disjointness" (tmiasko's
  proposal in #45725, 2025-07-01).** When InstCombine wants to fold a
  comparison that is only valid if two allocas do not overlap, it could ensure
  disjointness by inserting `start(x); start(y); end(y); end(x)` at function
  entry: "Tag x and y, ensuring that their storage is disjoint." The proposal
  is sound only if the producers honor it. It also conflicts with (#131927):
  InstCombine currently *removes* such marker pairs, and the proposal relies
  on the pair still meaning "x is live here" — the two transforms are
  inconsistent.

- **"Tag allocas that need distinct addresses" (nikic, rust#107975; Ralender,
  #143800).** Nikic: "I don't see any solution to this apart from an explicit
  distinct address marker on the alloca", analogous to `unnamed_addr` on
  globals but in the opposite direction ("If allocas for which a disjoint
  storage assumption has been made were specially tagged, they could be
  excluded from stack coloring"). Ralender: "tagging allocas that need to stay
  distinct ... and whenever the IR folds an icmp based on distinct provenance,
  it tags the allocas as distinct from each other. ... it would not be legal to
  remove a tag from an alloca under any circumstances." Open problems: inlining
  turns one alloca into many logically distinct variables (each inlined copy
  needs its own tag or its own alloca); tags accumulated by a *fold* make the
  fold itself semantics-affecting (folding `a != b` to false must *cause* the
  alloca to become distinct, i.e. the transform is not a pure
  simplification); bitcode/upgrade compatibility; interaction with `sret` and
  by-value arguments.

- **"Treat comparison after death as UB / poison (C-style pointer zapping)."**
  C11 makes a pointer value indeterminate when its object dies (6.2.4p2);
  C++20 makes "any other use" of an invalid pointer implementation-defined
  ([basic.stc]/4). But LangRef explicitly says non-dereferencing operations
  including `icmp` and `ptrtoint` on a dead object "return a valid result",
  precisely so that address computation can be moved across lifetime
  boundaries. Rust rejects pointer zapping: safe code may compare dangling
  pointers and it must be consistent (rust#107975; UCG#206). And even in C,
  the standard permits the comparison to observe reused storage in
  implementation-defined ways, so the compiler may not invent contradictions.

- **"Disable stack-coloring."** `-no-stack-coloring` is an escape hatch
  (#99887, #95630), but stack usage explodes for inlined code and coroutines
  (#43598) and with it performance. LLVM's own history: stack reuse was the
  goal from 2009 (#3733); the pass is on by default and protected by
  `ProtectFromEscapedAllocas` (also off by default).

## 1.5 The questions a solution must answer

These are the questions this dossier is meant to make precise. Each is
elaborated with sources in `07-open-questions.md`.

1. **Identity**: When are two allocation instances the same/different? Is
   identity a property of the `alloca` instruction, of a dynamic activation, or
   of a *lifetime period*?
2. **Address assignment**: Which addresses may an allocation occupy, and how do
   addresses relate across different allocations (uniqueness, adjacency,
   reuse)? When is the address observable?
3. **Liveness**: What exactly is the "lifetime" of an allocation, and is it
   derived from markers, from uses, from an explicit construct, or from the
   function's frame layout? Who may shrink/extend/move it, and what must stay
   invariant?
4. **Escapes**: What can be inferred from the fact that an address escaped, and
   how does that constrain reuse? (Today: escape disables most analysis but
   coloring still merges escaped slots; see #126252, #51838.)
5. **Cross-boundary consistency**: `icmp`, `ptrtoint`, integer arithmetic,
   `memcmp` of stored bytes, `hash` — all must agree on equality; equally, all
   optimizations relying on either distinctness or reuse must agree.
6. **Optimization interface**: Which transformations must the new
   representation enable or preserve (see `05`), and which checks must be
   cheap enough to run in the middle end (verifier-level)?
7. **Scope boundaries**: inlining, EH/landing pads, coroutines, `setjmp`,
   dynamic allocas/VLAs, `alloca` in non-entry blocks, multiply-executed
   allocas, threads (each thread's stack), and non-integral/ptrauth pointers.
