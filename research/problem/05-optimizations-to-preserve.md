# 05 — Optimizations to Preserve (and Behaviors to Fix)

A replacement representation is judged by what it enables. This document
catalogues every optimization/use-case that today depends on `alloca` +
`llvm.lifetime` semantics, with concrete code, the measured stakes, and the
part of the current model that supports it. It also lists the optimizations
that are *unsound today* and therefore must be expressible as illegal in a new
model (so that the design does not merely preserve the bugs).

Notation: "needs L" = needs lifetime/disjointness information; "needs I" =
needs address identity; "needs R" = needs storage reuse.

## 5.1 Stack slot reuse (R2/R5) — the reason lifetime intrinsics exist

### 5.1.1 C block scopes

`StackColoring.cpp`'s motivating example:

```c
void bar(char *, int);
void foo(bool var) {
  A: { char z[4096]; bar(z, 0); }
  char *p;
  char x[4096];
  char y[4096];
  if (var) { p = x; } else { bar(y, 1); p = y + 1024; }
  B: bar(p, 2);
}
```

Naive compilation uses 12 KiB; with reuse, one 4 KiB slot suffices. This
example *requires* ignoring the lexical scopes of the declarations, which is
what `stackcoloring-lifetime-start-on-first-use` provides (`x`/`y` are in the
same scope; their *use* regions are disjoint). Note: this is the flagship
example of the pass and it depends on the marker-shrinking behavior that
Class B bugs show is unsound for escaped addresses. Any replacement must be
able to do at least this example, presumably with identity information that
distinguishes `z`, `x`, `y` and proves the use regions disjoint.

### 5.1.2 Inlining and loops

The original 2009 issue #3733: after inlining, the inlined callee's locals
accumulate; before lifetime markers the inliner had an "alloca merging" hack.
Today the inliner emits marker pairs around inlined locals and StackColoring
recovers the stack slots. Measured:

- "disabling inliner alloca merging cost only +0.02% stack on the test-suite
  *because* lifetime markers took over" (Discourse t/41975) — i.e. the marker
  mechanism is doing the inliner's old job and any replacement must carry it.
- Julia's opt-in experiment (JuliaLang/julia#62369): adding `lifetime.start`
  right after each alloca (no `end`) reduced frames by 46–67% on hot
  functions (9696 B → 3168 B for `expand_forms_2`).
- Coroutine frames are sized from stack usage; C++ coroutine wrappers with
  lots of `co_await`s grow linearly without reuse (#43598).

Relevant: the same alloca appears in multiple inlined copies; after inlining,
"one alloca" is logically several variables with disjoint lifetimes. Efriedma's
requirement list explicitly calls this out ("If a variable has multiple
lifetimes (when optimizations like inlining clone code), the separate lifetimes
have the same provenance and the same address"). Any design must either split
allocas at inlining time or represent the multiple lifetimes per allocation.

### 5.1.3 Merging locals at the source/MIR level (Rust)

The Rust opsem discussion (UCG#206, JakobDegen 2022) lists three optimizations
that a "distinct live locals" guarantee would enable or forbid:

```rust
// (1) reuse the slot of x after x's last use
let mut x = 5;
foo(&x);
x = 10;          // last use of x
let y = 5;
foo(&y);         // can x and y share the slot?

// (2) merge x and y entirely
let x = 5;
let y = 5;
foo(&x, &y);     // may x and y be the same object?

// (3) eliminate the copy through x
let mut x = input();
foo(&x);
x += 10;
let y = x;       // merge x and y after the update
bar(&y);
```

Ralf Jung's position: guarantee distinct addresses for locals that are *live*
at the same time (which permits (1) and (3), forbids (2) unless the merged
object is a single allocation); JakobDegen's alternative: no uniqueness at all
(provenance disambiguates), which permits all three but breaks
`HashMap<*const T>`-style code. UCG#312 meanwhile decided *not* to guarantee
that a local lives "on the stack" at all. This is the same design space as the
C++/C cases above but at a different IR level: a future LLVM representation
that wants to serve Rust should let the frontend express "these two locals may
share storage" (or at least not force the frontend into `black_box`-style
barriers), while keeping address observations consistent.

### 5.1.4 Frontend gap: temporaries

C++ temporaries and C23 temporary-lifetime objects mostly get no markers in
clang (#43598, #68746, #68747, Discourse t/72144), so they cannot be reused;
the fix (D74094) was re-landed and reverted twice. C++ examples:

```cpp
struct test {
  test(test&&);
  void Extend(test v);
  int data_[4096];
};
test test_func(test t) {
  t.Extend(static_cast<test&&>(t));   // temporary 'test' argument copy
  t.Extend(static_cast<test&&>(t));   // another one
  return t;
}
```

clang: 32768 B stack; GCC: 16392 B. C23 6.2.4p8 says temporary-lifetime
objects "need not have a unique address", which is one of the reasons the
frontend fix is delicate. A new representation should make this pattern
expressible and cheap (the "many short-lived temporaries in one expression"
case is the largest single source of stack bloat in C++).

### 5.1.5 How markers map to slots today (the mechanism a replacement must replace)

The following implementation facts are load-bearing for judging designs:

- A slot with **no** lifetime markers is "always in scope" and is *never*
  merged by StackColoring (L1); marker-free allocas therefore do not get the
  reuse benefit at all (verified: `reproducers/ir/25`).
- A slot with **exactly one** marker pair uses the first-use/last-use interval
  (`stackcoloring-lifetime-start-on-first-use=true`), which is why #132085
  (overlapping markers) can share a slot.
- A slot with **more than one** marker pair is "degenerate": its live range is
  taken from the markers, conservatively. Marker multiplicity is therefore a
  semantic switch, and tmiasko's tag proposal (#45725) works only by flipping
  it: inserted tag pairs make the slot degenerate and prevent merging; one
  InstCombine run then deletes the empty tag pairs and the protection is gone
  (verified: `reproducers/ir/24*`).
- The **inliner** synthesizes marker pairs for inlined allocas that had none:
  one start, but one end per exit path of the inlined body (verified:
  `reproducers/ir/23`). Marker multiplicity is thus produced by normal
  inlining, without user markers.

## 5.2 Address-identity folds (R6) — the optimizations that *need* distinctness

### 5.2.1 C++ self-assignment through `this`/`sret` (the measured regression)

```cpp
// 7zip CPP/Common/MyString.h, line ~250 (llvm-test-suite)
CStringBase& operator=(const CStringBase& s) {
  if (&s == this) return *this;
  ...
}
```

When inlined, `this` is typically an `sret` argument or a temporary alloca and
`&s` is another pointer; the check can only be eliminated if LLVM knows the two
pointers are distinct. `sret` is not always `nocapture` (NRVO), and the
attribute cannot be inferred for `linkonce_odr` functions because of potential
derefinement (nikic, rust#107975). Removing the disjoint-alloca assumption
left this comparison in the code and measured as a significant llvm-test-suite
regression. This optimization needs *both*:
- an identity guarantee (two live objects differ), and
- a way to know that `&s` cannot equal `this` even though both escaped.

Verified shape (`reproducers/cpp/self-assignment-escaped.cpp`): both objects
are allocas, both addresses are captured through an opaque call, both carry
`lifetime.start/end` markers, and the self-assignment comparison is still gone
from the optimized IR. Only the unconditional InstSimplify assumption can
account for that (`foldAllocaCmp` refuses captured allocas), so this is the
exact optimization that a replacement has to justify.

### 5.2.2 Heap/stack disjointness (`malloc`/`new` vs locals)

```cpp
void p() {
  int *mData;
  int mStackData[10];
  mData = new int[12];
  if (mData != mStackData) delete[] mData;
}
```

#21930: the branch should disappear. Justified by C++ CWG 1338 (new's storage
is disjoint from other accessible objects) and by `noalias`-return reasoning;
also helps `SmallVector`-like code. The implementation is
`isAllocDisjoint`/`IsNoAliasCall` and the unescaped-allocation fold
(`isAllocLikeFn` + capture check), with the #54002 FIXME about consistency.
Needs I (and a consistency mechanism across all observations, cf. #54002).

### 5.2.3 Unescaped allocations and "guessing" addresses

```c
void foo(int *p) {
  int i;
  for (int j = 0; j < 2; j++)
    if (&i == p + j) puts("ok");
}
```

#34450: `foldAllocaCmp` folds all equality comparisons of an unescaped alloca
to false at once (the consistency strategy). The *general* form (caller passes
every possible address, #34450; Rust #130388) is sound only if the compiler
commits to one address for the unescaped object and all observations agree. RalfJung's criterion (rust#130388): a single fold is
justifiable ("we can always put `a` at an address different from `p`"), but
"it is important that `a` then really does not actually live at address
`p.addr()` -- if we can get contradictions that way, that would still be a
bug". Needs I plus global consistency; the current implementation provides it
by syntactic luck (single use, no loop) rather than by semantics. The
reproducer no longer folds (the loop is optimized away before the alloca fold
applies, nikic in the issue, Sep 2026), but the syntactic proxy is still in
`foldAllocaCmp` (verified: `reproducers/ir/08`). The malloc analogue of the
same fold is gated off when the allocation escapes into another observer, and
the fold keys off the `allockind` attribute rather than the libc name
(verified: `reproducers/ir/20`; #54002's exact contradiction is therefore not
constructible in this checkout).

### 5.2.4 Merging of `unnamed_addr` globals/functions

The working analogue of "may or may not be equal, consistently": merging is
allowed, splitting is not; comparisons of two `unnamed_addr` candidates are
folded only when consistent (bz47090). Relevant as a design template for
allocas (nikic's "tag" idea is the inverse: prohibit merging for tagged
allocas).

### 5.2.5 `byval` and pointer-equality idioms

By-value arguments are caller storage copied into the callee; they participate
in the same distinctness reasoning (`isAllocDisjoint`) and, after coalescing,
can already be observed at the same address as a local (Majnemer's example:
`void f(S a) { S b; printf("%p %p", &a, &b); }` printing equal addresses,
Discourse t/38305). Any model of "distinct live locals" has to decide what
`&byval_arg` means relative to locals; today it is a data-layout accident.

## 5.3 Dead-store and load-based optimizations (R7) — lifetime as
kill/deallocation

The original semantics (Nick Lewycky, t/25721; the current DSE implementation):

> "You can almost entirely model lifetime.start and lifetime.end as being a
> store of undef to the address. However, they're the tiniest bit stronger.
> With a store of undef, you can delete stores that precede (with no
> intervening load) and loads that follow (with no intervening store). On top
> of that, a start lets you delete loads that precede, and an end lets you
> delete stores that follow."

Concretely:

### 5.3.1 Stores before `lifetime.end` are dead

DSE models `lifetime.end` as a memory terminator (like `free`):
`DSEState::isMemTerminatorInst`/`getLocForTerminator`. Example:

```c
void f(void) {
  char buf[4096];
  memset(buf, 0, sizeof buf);   // dead if nothing reads buf afterwards
  use(buf);
}                                // lifetime.end inserted here
```

The store-elimination depends on the marker, not on use analysis, because
`use` could have stashed the pointer.

### 5.3.2 Stores before `lifetime.start` are dead; loads before start are poison

`lifetime.start` marks the object as (re)initialized/undefined; a store to an
uninitialized object that is fully overwritten can be removed. This is also why
PromoteMemToReg had to insert `store undef` when removing a marker pair
(`#191909`), and why SROA has load-only-promotion special cases (`#135382`).

### 5.3.3 Memory-use analysis in general

MemorySSA, GVN, LICM, etc. treat the markers as barriers/kills in ways that
suppress or enable folding; a replacement must have explicit clobber/kill
semantics that these clients can query. The 2025–2026 bugs (#194940: MDA
ignoring may-alias lifetime intrinsics; #132952: GVN load PRE above start)
show both directions. A subtler example is #53978 (2022, open): the *only*
difference between two IR versions of a Rust function is where the
`lifetime.end` of a temporary occurs, and one version optimizes to `false`
while the other does not — the marker position changes the CFG shape enough to
defeat CorrelatedValuePropagation. Marker placement is therefore part of the
optimization interface even when the markers are not themselves optimized.

## 5.4 Copy/memset elimination across lifetime boundaries (MemCpyOpt)

rust#21786's example:

```rust
struct Big { large: [u64; 100000] }
#[inline(never)] fn foo() -> Big { Big { large: [123; 100000] } }
pub fn test_func() { let x = foo(); test::black_box(x); }
```

Historically, `%x` and the temporary `%arg` were two allocas with abutting
lifetimes, so `memset(%arg); memcpy(%x, %arg)` could not be simplified into one
`memset`. The resolution: "LLVM MemCpyOpt was taught to extend allocation
lifetime when necessary to perform optimization" (tmiasko, 2025). The same
problem was reported by Björn Steinbrink for Rust in 2015 (Discourse t/35591:
"I made the lifetime regions as small as possible, and sometimes an alloca
starts its lifetime too late for the optimization to happen"), with the fix
"Optionally extend alloca lifetimes to allow for callslot optimization"
(D7984). Note: this requires that extending a lifetime is legal, i.e. lifetime
markers are not hard constraints in that direction. The opposite direction (shrinking use
ranges in StackColoring) is where the bugs come from. A new model must say
which direction of lifetime change is allowed:
- markers as *permissions* to reuse may be moved/shrunk by the optimizer
  (enabling more reuse), but then address identity must follow;
- markers as *guarantees* to the frontend may be extended but not shrunk
  without invalidating identity assumptions.
The current model conflates both, and Pass A shrinks while Pass B extends.

## 5.5 Speculative motion and pass interplay

- **LICM/store promotion**: a load hoisted out of a `lifetime` region is
  `poison` (fine for evaluation), but a store hoisted out is UB and must be
  prevented (#51838). Scalar promotion must check "is the alloca live here".
- **GVN/PRE**: must treat `lifetime.start/end` as clobbers of the alloca's
  memory (address of the same alloca, different lifetime period) — the bug in
  #194940/#132952; also PHI-of-marker-operand cases (#167733).
- **SimplifyCFG**: speculated loads from dead objects → poison, allowed;
  speculated *stores* must not happen.
- **InstCombine**: deleting empty `lifetime` pairs is observable (#131927);
  the current behavior of *adding* `lifetime.start` to prove disjointness
  (tmiasko's proposal) would be the inverse transform. A model must state
  when marker manipulation is a no-op.
- **JumpThreading/GVN operand rewrites**: replace markers' operands with PHIs
  or other allocas (#167733, #151785) — today these produce verifier-rejected
  IR; a model must define what happens (drop? clone?).

## 5.6 Coroutine frame selection

CoroSplit puts an alloca in the coroutine frame iff its address may be live
across a suspend point. It uses `lifetime.end` as a signal (#88806): with an
`end` before the suspend, the object stays on the stack; without it, in the
frame. Chuanqi Xu's rule (t/78451): the address must be stable across all
lifetime ranges of the same alloca (otherwise leaked pointers could change
value); Hans Wennborg's formulation: "An object may be omitted from the coro
frame if all coro suspend points occur outside the object's lifetime". This
is a *semantics* need: the representation must determine "live across a
suspend point" and "address stable across ranges" precisely. (Current LangRef:
the address does not change on second start; Miri: it may.)

## 5.7 Alias analysis and escape analysis

- Allocas don't alias globals or heap (while live) — BasicAA's underlying
  object reasoning; a byte-level representation of locals (Rust uses
  `alloca [N x i8]`, Discourse t/89969) must not lose this.
- The `captures` attribute split (address capture vs provenance escape) is the
  2025–2026 framework intended to keep alias analysis (provenance) independent
  of address-identity optimizations (#116990, RFC t/81420; `captures(address)`
  "excludes anything that may affect object identity", nikic in t/90326).
  `icmp` is explicitly "address capture, not provenance escape".
- The heap-to-stack pass (Attributor) relies on `nocapture`/`captures` to
  decide that an allocation can be moved to the stack; today it is overly
  conservative because `ptrtoint`/`icmp` count as captures (Ayke van Laethem,
  t/81420) — i.e. the model's need to track address observation is already a
  known limitation for *heap* objects too.

## 5.8 Sanitizers and diagnostics

- ASan use-after-scope: `lifetime` regions map to poisoned memory; requires
  all markers of an alloca to be visible (`HasUntracedLifetimeIntrinsic`
  fallback), which is precisely the property the model must guarantee.
- HWASan/MemTag stack: `lifetime.start` unpoisons; a load before start traps;
  formally the load is `poison`, so the trap is an implementation convention
  (#194940 discussion) — the design should keep these regions expressible.
- Clang `-Wreturn-stack-address`-style diagnostics and the new LifetimeSafety
  static warnings operate on the same marker regions (Clang Static Analyzer
  uses them as the "free moment", t/90861).

## 5.9 Behaviors that are unsound today and must be *expressible as illegal*

Anything the new representation cannot forbid will reproduce the catalogued
bugs. The minimum set:

1. Folding `icmp eq` of two allocations to a constant when any observation of
   either address could contradict it (#45725, #34450, #130388, #54002).
2. Merging storage of two allocations whose live regions overlap, including
   when the overlap exists only on an infeasible path that optimizations can
   delete (#169361) or when the backend shrinks the live ranges (#132085).
3. Moving a memory *store* out of a live region (to dead storage) — nikic
   names LICM store scalar promotion as the remaining case (#51838, #157852),
   but no live reproducer could be built in this checkout: the original C
   reproducer is independently invalid, and marker-bracketed loop bodies are
   not promoted (see `03` C4). This remains a specification gap that a design
   must close, not a demonstrated pass bug.
4. Deleting marker pairs whose only effect was to keep two lifetimes
   overlapping (#131927).
5. Hoisting loads that must be `poison` into real loads (GVN PRE, #194940,
   #132952) — i.e. treating a dead load as a genuine read of the slot. Fixed
   in this checkout (MDA treats the markers as clobbers; verified:
   `reproducers/ir/21`), but the fix is about a pass discipline, not about the
   representation; a new design should not have to rely on every pass
   remembering it.
6. Assuming that pointer values remain usable for `icmp`/`ptrtoint` after
   storage death in a way that ignores reuse (Class A/B), *or*, conversely,
   assuming they may become arbitrary without an explicit zapping point (C6).
7. Deciding address identity from observation sites ("if the program can
   tell") without a bounded, verifiable criterion (C1). The same failure shape
   exists without lifetime markers at all: dynamic allocas plus
   `stacksave`/`stackrestore` (verified: `reproducers/ir/22`).
8. Synthesizing markers syntactically in a way that later canonicalization
   deletes (the tag proposal vs. empty-pair removal, `reproducers/ir/24`), or
   that changes a slot between the first-use and the degenerate-marker regime
   (`reproducers/ir/23`).

## 5.10 Summary table

| Optimization / use case | Needs | Current support | Risk if removed |
| --- | --- | --- | --- |
| Block-scope slot reuse | R, L | StackColoring (first-use) | stack size, perf |
| Inlining/loop frame recovery | R, L | inliner markers + StackColoring | stack size (measured 0.02% test-suite when disabled) |
| C++ temporaries reuse | R, L | missing frontend markers | 2× stack (#43598) |
| Coroutine frame selection | L, identity across ranges | lifetime.end presence | frame size or correctness (#88806/#86580) |
| DSE before `lifetime.end` | L (kill) | DSE memory terminator | lost DSE |
| Kill before `lifetime.start` | L | PromoteMemToReg/SROA | lost DSE/promotion |
| MemCpyOpt copy elimination | extensible L | MemCpyOpt extends markers | lost memcpy elimination |
| SROA/load-only promotion | L | lifetime handling in SROA | lost promotion |
| C++ self-assignment via sret | I | disjoint-alloca fold | measured regression (7zip) |
| `malloc`/`new` vs local | I | isAllocDisjoint, unescaped fold | lost branch elimination (#21930) |
| Single-use unescaped fold | I + consistency | foldAllocaCmp | lost constant folds |
| `unnamed_addr` merging | consistency | one-way merge rule | binary size |
| Sanitizer poisoning | L | marker regions | sanitizer coverage |
| heap-to-stack | address-capture tracking | captures(address) (partial) | lost optimization |
| Static frame lowering | R4 | StackColoring + PrologEpilog | no static frame |
| Verifier-checkable model | R1/R6 | none | unsoundness persists |
