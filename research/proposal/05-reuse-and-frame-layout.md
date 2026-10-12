# 05 — Reuse and the Frame Layout

## 5.1 What reuse means

Reuse is the **placement**: two objects share storage iff `Π` gives them
overlapping extents. Sharing is legal exactly when the objects are not forced
apart:

```
Separate(o1,o2) := MayOverlap(o1,o2)        -- M1: overlapping lifetimes
                 ∨ (o1,o2) ∈ Constr         -- M2: explicit constraints
                 ∨ distinct(o1) ∨ distinct(o2)
```

Everything else may be co-located or not, as the layout chooses. There is no
shrinking, no use-interval heuristic, no marker matching, no commit pass: the
layout is a function of the final ranges and constraints.

## 5.2 `MayOverlap`

`MayOverlap(o1,o2)` = some execution has a live range of both simultaneously.
Computed from range endpoints and the CFG:

- **cheap, sound over-approximation**: block-granularity may-live set
  intersection — one bit-vector dataflow over the CFG (`Live` in `02` §2.2.1);
- **exact**: per pair of range sites, 4-state product reachability:
  `opener(r2)` reachable from `opener(r1)` avoiding ends of `r1`, or
  symmetrically, `O(V+E)` per pair.

The layout and the certificate may use either (over-approximation can only add
constraints, i.e., reduce reuse). The two dossier cases:

- `#132085` (loop-carried co-liveness, overlapping declared ranges) is exactly
  `MayOverlap`; the old `LiveInterval` heuristic could miss it, the dataflow
  cannot.
- `#169361` (overlap only in a never-executed block) is a genuine
  `MayOverlap`; if a fold used it, the fold added a constraint, so deleting the
  block changes nothing. If no fold used it, the layout simply re-evaluates.

## 5.3 The layout

Given the final IR:

1. compute `Separate` (M1 ∪ constraints ∪ distinct);
2. order objects deterministically (definition order; largest first for
   packing);
3. place each object at the lowest aligned offset whose extent does not overlap
   any already-placed object it must be separated from; non-separated objects
   may overlap partially (packing small dead objects into large ones);
4. emit frame indices — no IR rewriting, no RAUW, no post-isel edits (this
   removes the `#46103` class).

Properties:

- **Cannot fail**: a fresh extent is always available.
- **Deterministic**: same IR → same layout (placements are observable).
- **Frame size = f(Separate, sizes, alignments)**: the packing heuristic is the
  only quality knob; correctness is the exact `Separate` relation, re-checked
  by the V6 certificate.
- **No shrinking, ever**: the layout never narrows a range; declared lifetime is
  respected. This is the change that kills `#132085` by construction.

## 5.4 Inlining

1. Clone objects and ranges; clone constraints with their operands.
2. Insert `frame.separate` for every cross-frame relation that would otherwise
   become co-locatable (2.6.6): comparisons of a cloned object against caller
   values, and address-observed cloned/caller pairs (conservative capture
   rule). Pairs already covered by `MayOverlap` (both live during the call)
   need nothing.
3. Ranges live at a return get an `end` per exit path (as today's inliner does
   for `lifetime.end`); if impossible (critical edges, `musttail`), leave the
   range live — a widening.
4. Objects whose callee had no explicit range get an explicit range for the
   inlined region, so the layout can reuse them; this is the faithful mapping of
   "one activation" to "one inlined region".

Stack-size properties:

- No marker synthesis, no "degenerate slot" regime, no per-call-site
  partition/group machinery to maintain.
- Cross-call reuse of unobserved objects is free; cross-call reuse of observed,
  disjoint-range objects is restricted by the constraints from step 2 — that is
  the price of preserving the source's forced inequalities.
- The measured baseline (`+0.02 %` stack when the inliner's alloca merging was
  disabled, because markers took over) is preserved in spirit.

## 5.5 Splits, merges, promotion

- **Promotion** (mem2reg): deletes the object; address observations block it, as
  today.
- **Independent split** (SROA): replace an object by new objects. Allowed only
  when the object is unobserved (no `icmp`/`ptrtoint`/`ptrtoaddr`/capture, and
  no `frame.separate` operand — the constraint is the observation that prevents
  the fold-erasure loophole). Unobserved objects are exactly those for which
  nothing about addresses can be observed, so splits are free.
- **Identity merge**: same condition; the survivor keeps its flags and
  constraints.
- **No sub-extent ranges**: lifetimes are per object; pieces of an object that
  need separate lifetimes are separate objects (created by the frontend or by an
  unobserved split). This keeps the range algebra trivial (no intra-object
  concurrency, no partial extents) and the verifier small.
- **MemCpyOpt**: copy elimination by range extension (always sound) or by
  removing unobserved objects; never by inserting an `end` inside a loop.

## 5.6 Coroutine frames

An object goes into the coroutine frame iff some of its ranges has a suspend
point in its live region (a syntactic query). A range spanning a suspend keeps
its value, provenance and address (`Π` is fixed per activation). This replaces
the "presence of `lifetime.end`" heuristic (`#88806`) with an exact query.

## 5.7 Measured cost

First-hand in this checkout (`build/bin/{clang,llc,lli}`):

| Example | Today | ESC |
| --- | --- | --- |
| `05` §5.1.1 `foo` (`z`,`x`,`y`, 4 KiB each) | **8200 B** with default *and* with `-stackcoloring-lifetime-start-on-first-use=0`; one slot merged, one separate | 8192 B (two extents): `z`/`x` disjoint, `x`/`y` declared overlapping |
| inlined C++ self-assignment | comparison eliminated; ranges overlap | preserved: mutating fold + constraint; layout separates |
| `#132085` `lli` | exit 1 with first-use on, 0 with it off | 0, forced by M1 |
| `#45725` under `instsimplify` | `f(true); f(false)` | no fold (F7): consistent |

An independent measurement during the proposal phase: disabling the first-use
shrink on 21 large C++ TUs of `llvm/lib/Support` + `llvm/lib/IR` costs
**+0.71 %** total frame bytes (90 504 → 91 144), most files unchanged, with the
pass's own `b1..b5` pattern losing 33 % (0 % for the nested-scope variant).
That is an upper bound for scope-based producers: ESC additionally recovers
reuse from precise frontend ranges, and frontends that know tighter scopes
(Julia's GC liveness, C++ temporaries) can declare them.

The only deliberate optimization loss is the `#34450` "unescaped alloca vs
arbitrary pointer" fold, which is unsound as implemented and not reproducible in
this checkout.

## 5.8 Constraint lifecycle

- **Created** by: mutating folds (F2/F6), the inliner (2.6.6), frontends (rare
  guarantees).
- **Never removed** in the default pipeline; constraints are small and
  positional-irrelevant, so cleanup would be optional.
- **Residual waste**: a constraint stays if the folded value later dies — at
  most one unreclaimed slot per such fold. Reclaiming it needs a proof that no
  surviving use observes the pair (an optional cleanup pass; `08` §8.2). This is
  the price of having no committed partition to maintain; it is paid only for
  folds that actually happened.

## 5.9 What replaces `StackColoring`

| Today | ESC |
| --- | --- |
| machine-level `LIFETIME_*` + interval merge | IR-level `Separate` + deterministic packing |
| marker matching (`GetUnderlyingObjects`, depth-limited) | range operands are direct |
| `first-use` shrink (the `#132085` bug) | deleted; declared ranges respected |
| one-pair vs many-pairs regime switch | deleted |
| `ProtectFromEscapedAllocas` | irrelevant; unobserved objects are freely splittable |
| IR mutation / RAUW (`#46103`) | frame indices only |
| `-no-stack-coloring` escape hatch | not needed |
| `exposesReturnsTwice` bail-out | conservative may-live at `returns_twice` |
