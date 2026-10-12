# 05 — Storage Reuse and the Frame Layout

## 5.1 What "reuse" means

In AGS, reuse is the *placement*: two objects share storage iff `Π` gives them
overlapping extents. Sharing is legal exactly when:

- they are `CoLocatable` (2.2.3): same group, or at least one uncommitted, and
  neither `distinct`; **and**
- they do not `MayCollide` (2.5, M1).

The first condition is a committed fact (read by folds); the second is a
property of the declared ranges (read by the layout). There is no third
mechanism, no heuristic, no hidden shrink: **reuse is a function of the IR**.

## 5.2 `MayCollide`

`MayCollide(o1,o2)` = there is an execution in which byte-overlapping ranges of
`o1` and `o2` are simultaneously live.

- **Exact**: product reachability per pair of byte-overlapping range sites
  (4-state automata; `O(V+E)` per pair). This is what the commit uses for
  quality and what the layout's certificate uses on demand.
- **Cheap sound over-approximation**: block-granularity may-live set
  intersection. This can only *add* constraints (more separation, less reuse);
  it can never co-locate a colliding pair.

Both are computed from the range structure (openers/ends and the CFG), never
from uses; the estimation is stable under use rewrites. The two properties that
matter for the dossier:

- The `#132085` cases (loop-carried co-liveness, overlapping declared ranges)
  are exactly `MayCollide`; the old `LiveInterval`-based pass could miss them,
  the dataflow cannot.
- The `#169361` case (overlap only in a never-executed block) is a genuine
  `MayCollide` and is therefore separated; the fact is committed, so deleting
  the block later cannot change it.

## 5.3 The commit's policy

`frame-commit` (2.7) materializes **fold-relevant conflicts**: pairs that
`MayCollide` *and* that a live equality/inequality comparison compares (directly
or through `ptrtoint`).

1. every fold-relevant pair is put in different colours — the colour difference
   is what makes the fold stable against later range changes (M1 already forces
   the layout to separate them while the overlap lasts);
2. pairs a frontend asked to separate (`distinct`, pre-assigned groups) are
   constraints and are respected as such;
3. a `MayCollide` pair that **no comparison uses** is deliberately **left
   uncommitted**: M1 keeps the layout from co-locating it while the overlap
   lasts, and if the overlap later disappears (a legal shrink, dead-path
   deletion) the layout merges the pair and the storage comes back. Only
   fold-relevant pairs pay the permanent-separation cost;
4. objects untouched by fold-relevant conflicts stay `⊥` (wildcard): they may
   share with anything, no fold claims anything about them.

A conflict-involved object that is compatible with several colours is placed in
one of them (first-fit; a cost model may choose): a partition cannot keep all
sharing options of such an object, and that is the only price of materializing
the folds. It is confined to the objects that need folding.

The measured fold (`05` §5.2.1, the inlined self-assignment) is case 1, so it is
preserved. The disjoint-scope comparisons of `#107975` do not `MayCollide` and
are therefore not folded — the *correct* default: folding them was exactly the
reported unsoundness. A frontend or a cost-modeled policy may opt into
separating such pairs anyway when the storage is cheap relative to the
comparison.

**Why re-merging is not an option.** If a later transformation removes a
fold-relevant pair's overlap, the colour difference stays: re-merging would add
co-location freedom for a pair whose comparison was already folded to a
constant, which is precisely the `#131927`/`#169361` failure. The cost of a
disappeared fold-relevant overlap is at most one unreclaimed slot; the cost of
re-merging is a miscompile class. Non-fold-relevant pairs are never separated in
the first place, so they do not have this cost at all.

**Residual waste, and why it is accepted.** A pair can be materialized and still
never fold: a folding pass may decline, or the folded constant may later become
dead. Then the permanent separation buys nothing. The default minimizes this by
(i) requiring a *live* and *foldable* comparison (the gate above) and (ii)
re-running the commit after operand canonicalization, so a comparison that only
becomes foldable later is materialized then. What remains is at most one
unreclaimed slot per such pair. AGS does not try to reclaim it by tracking
folded constants and re-merging: that would reintroduce fold-created state (the
D2-style pin) and, with it, the `#131927` class. A "fold ledger" (a reference
count on the pair, decremented when the folded constant dies) is conceivable and
is listed as an open problem (`08` §8.2), but it is complexity bought with a
bounded quality gain, not a correctness requirement. The measurement plan
(`07` §7.7) counts materialized pairs that produced no fold; if that number is
significant, the gate (or the ledger) is the knob to turn.

## 5.4 The layout

Given the final IR, the layout pass computes the separation relation:

```
Separate(o1,o2) := ¬CoLocatable(o1,o2) ∨ MayCollide(o1,o2)      (M2 ∨ M1)
```

and places every object in the frame:

1. order objects deterministically (definition order; largest first for
   packing quality);
2. for each object, find the lowest aligned offset whose extent does not overlap
   the extent of any already-placed object that it must be separated from
   (first-fit); if none exists, extend the frame;
3. emit frame indices (no IR rewriting, no RAUW, no post-isel edits — this
   removes the `#46103` class).

Properties:

- The result is always valid (a fresh extent is always available): the layout
  cannot fail.
- Different runs on the same IR produce the same layout (determinism matters
  because placements are observable).
- The frame size is a function of `(Separate, sizes, alignments)`; the quality
  of the packing is the only heuristic, and it is a *quality* question — the
  correctness condition (M1/M2) is exact and re-checked by the certificate (V6).
- Because non-separated objects may partially overlap, small objects pack into
  the dead parts of large ones (the long-standing StackColoring TODO).

The backend realizes the layout: each object becomes a frame index; there is no
`StackColoring`, no `ProtectFromEscapedAllocas`, no
`stackcoloring-lifetime-start-on-first-use`, no degenerate-slot regime, no
`GetUnderlyingObjects` matching, and no machine-level lifetime marker movement
requirement. Sanitizer instrumentation still uses the range regions (as
instructions of the new model, not as movable annotations).

## 5.5 Inlining

1. Each callee object becomes a caller object (cloned declaration in the caller
   entry block), with its ranges copied.
2. Each callee group is mapped **injectively** to a caller group: fresh, or an
   existing caller group that the rules of 2.6.7 allow (all objects on both
   sides address-unobserved). `distinct` is copied.
3. The ranges live at a return get an `frame.end` on each exit path of the
   inlined region (the inliner already does exactly this for `lifetime.end`);
   if an end cannot be inserted (critical edges, `musttail`, `deoptimize`), the
   range is left live — a widening, sound.
4. Objects whose ranges overlap the call are already separated by M1 (both live
   during the call), so the common inlined-frame reuse is between objects with
   disjoint ranges; the cross-frame rule (2.6.7) applies only to those.

Stack-size consequences:

- No marker synthesis, no "one start per allocation, one end per return" marker
  multiplicity effect: a slot's regime does not depend on the number of
  `frame.end`s.
- The measured baseline for the inliner's stack behavior (`05` §5.1.2: the old
  "alloca merging disabled" experiment cost +0.02 % stack because markers took
  over) is preserved in spirit: reuse comes from the partition and the layout.
- Degenerate/multi-period locals no longer exist as a category: a local with two
  disjoint periods is one object with two ranges, placed normally (this is a
  structural win over today's "degenerate slot" conservatism).

## 5.6 Sub-extents, SROA, and splitting

`frame.range(%o, off, size)` opens a live range over a sub-extent; several such
ranges of one object may be live simultaneously iff their byte extents are
disjoint (the intra-object analogue of M1, verifier rule V4 clause 2). This is
how SROA expresses "one alloca, pieces with separate lifetimes" without
changing object identity: the pieces share the object's base and offset, so all
address facts stay exactly as before.

- **Sub-extent splits are always sound** and are the default for SROA/temporary
  lifetime splitting.
- **Independent splits** (pieces as new objects) are allowed only for
  address-unobserved objects (2.6.4); the pieces get fresh groups.
- **Promotion** (mem2reg) deletes the object; address observations block
  promotion as today.
- **MemCpyOpt's copy elimination** works by extending ranges (always sound) or,
  when it removes a temporary object entirely, by the unobserved-object rule.
  It never needs to insert an `end` inside a loop (the `#66403` bug shape).

## 5.7 Coroutine frames

An object must be materialized in the coroutine frame iff some range of it has a
suspend point in its live region (a syntactic query on the range structure).
Ranges that complete before the first suspend leave the object on the ramp
stack. A range spanning a suspend keeps its value, provenance and address
because `Π` is fixed for the activation. This replaces today's
"presence of `lifetime.end`" heuristic (`#88806`) with an exact query and makes
the address-stability requirement of `04` C9 automatic.

## 5.8 Measured cost (first-hand evidence)

The current checkout was measured for the two examples the dossier uses to
argue that reuse must be preserved:

| Example | Today (`clang -O2`, x86-64) | AGS |
| --- | --- | --- |
| `05` §5.1.1 `foo` (`z`,`x`,`y`, 4096 bytes each) | **8200 bytes** with the default pipeline *and* with `-stackcoloring-lifetime-start-on-first-use=0`; `-print-after=stack-coloring` shows `fi#1: dead`, one 4096-byte slot merged, the other separate | 8192 bytes with the commit's conservative colouring (two groups); 4104 bytes if the frontend emits precise ranges so that `x`/`y` are seen to be on path-disjoint branches (the `MayCollide` exact check) |
| the inlined C++ self-assignment fold (`05` §5.2.1) | comparison eliminated; the two objects' ranges overlap | preserved by construction (the commit separates the pair; M2 makes the runtime addresses differ) |
| `#132085` `lli` program | exits `1` with first-use on (merged, unsound), `0` with it off | `0`, forced by M1 (and by the commit's separation) |
| `#45725` IR under `opt -passes=instsimplify` | folds the direct comparison while `@compare` survives: `f(true); f(false)` | no fold unless committed; then both observations agree |

An independent measurement performed during the proposal phase (`work/`
candidate documents) on 21 large C++ translation units of `llvm/lib/Support` and
`llvm/lib/IR` found that disabling the first-use shrink costs **+0.71 %** total
frame bytes (90 504 → 91 144), with most files unchanged and the pass's own
`b1..b5` pattern losing 33 % (and 0 % for the nested-scope variant). Those
numbers use the *old* pipeline's shrink as the reference; AGS additionally
recovers reuse through the commit and precise ranges, so they are an upper bound
on the loss for scope-based producers. They must be re-measured with the real
implementation before acceptance (`07` §7.5).

The only deliberate optimization loss relative to today is the
`foldAllocaCmp`-style "unescaped alloca vs arbitrary pointer" fold (`#34450`),
which is unsound as implemented and not reproducible in this checkout. The
`#45725`-family folds (alloca vs alloca with disjoint lifetimes) are *not* lost:
they become F3 folds whenever the commit separates the pair.

## 5.9 What replaces `StackColoring`

| Today | AGS |
| --- | --- |
| machine-level pass over `LIFETIME_START/END` machine instructions | IR-level relation + deterministic packing |
| marker matching (`GetUnderlyingObjects`, depth-limited) | range operands are direct; no matching |
| `stackcoloring-lifetime-start-on-first-use` (default on) | deleted; liveness is the declared range |
| "one pair vs many pairs" regime switch | deleted; no degenerate slots |
| `ProtectFromEscapedAllocas` (off by default) | escape is irrelevant; the separation relation is explicit |
| merging overlapping declared ranges (`#132085`) | M1 forbids; the commit separates |
| IR rewriting / alloca RAUW (`#46103`) | frame indices only |
| `-no-stack-coloring` escape hatch | not needed for correctness; a size knob only |
| `exposesReturnsTwice` bail-out | R-LONGJMP conservative rule |
