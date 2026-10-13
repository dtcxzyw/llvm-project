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

- the may-live bit dataflow of `02` §2.2.1 (one pass over the CFG): a point
  where the object's bits meet is an overlap;
- **exact**: per pair of range sites, 4-state product reachability:
  `opener(r2)` reachable from `opener(r1)` avoiding ends of `r1`, or
  symmetrically, `O(V+E)` per pair.

The model uses this conservative relation everywhere. The two dossier cases:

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
- Same-object offset observations (`02` §2.2.3) impose nothing on the layout.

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
   inlined region (the faithful mapping of "one activation" to "one inlined
   region"), and, when that happens, all of the object's accesses are rewritten
   to the new range value — otherwise defined accesses become poison/UB (2.6.6).

Stack-size properties:

- No marker synthesis, no "degenerate slot" regime, no per-call-site
  partition/group machinery to maintain.
- Cross-call reuse of unobserved objects is free; cross-call reuse of observed,
  disjoint-range objects is restricted by the constraints from step 2 — that is
  the price of preserving the source's forced inequalities.
- Unobserved objects keep today's cross-call reuse (the `+0.02 %` baseline
  measured when the inliner's alloca merging was disabled). Observed objects
  pay a constraint per compared/captured pair: on a minimal shape (four
  captured 1 KiB locals inlined once) that is a 2× frame (1024 B → 2048 B).
  `captures(address)` precision bounds the set of pairs; the rule itself is
  fixed (`02` §2.6.6) and needs no measurement to be sound.

## 5.5 Splits, merges, promotion

- **Promotion** (mem2reg): deletes the object; address observations block it, as
  today.
- **Independent split** (SROA): replace an object by new objects. Allowed only
  when the object is unobserved (no `icmp`/`ptrtoint`/`ptrtoaddr`/capture, and
  no `frame.separate` operand — the constraint is the observation that prevents
  the fold-erasure loophole). Today's SROA already declines to split allocas
  whose addresses are used in non-load/store ways (measured: `-passes=sroa`
  keeps the whole alloca when a `ptrtoint` or `icmp` observes it), so this is a
  porting item, not a new regression; the visible difference is that a split now
  always produces **new objects with their own ranges**, never sub-extent views.
- **Identity merge**: same condition; the survivor keeps its flags and
  constraints.
- **No sub-extent ranges**: lifetimes are per object; pieces of an object that
  need separate lifetimes are separate objects (created by the frontend or by an
  unobserved split). This keeps the range algebra trivial (no intra-object
  concurrency, no partial extents) and the verifier small.
- **MemCpyOpt**: copy elimination by range extension (always sound) or by
  removing unobserved objects; never by inserting an `end` inside a loop.

## 5.6 Coroutine frames

An object goes into the coroutine frame iff its **address lives across a
suspend point**: a range of the object spans the suspend, or a pointer/exposed
value derived from it is live before the suspend and the object has a live range
after it. A range spanning a suspend keeps its value, provenance and address
(`Π` is fixed per activation). This replaces the "presence of `lifetime.end`"
heuristic (`#88806`) with a syntactic query on the range structure.

## 5.7 Measured cost and first-hand experiments

Run in this checkout (`build/bin/{clang,llc,lli,opt}`; raw logs in
`work/review/ir-experiments.md`):

| Example | Today | ESC |
| --- | --- | --- |
| `05` §5.1.1 `foo` (`z`,`x`,`y`, 4 KiB each) | **8200 B** with default *and* with `-stackcoloring-lifetime-start-on-first-use=0`; `-no-stack-coloring` gives 12288; coloring merges `z` with the declaration-disjoint `x`, `y` separate | 8192 B (two extents): `z`/`x` disjoint, `x`/`y` declared overlapping |
| inlined C++ self-assignment | the fold happens in the **inliner** (`CloneAndPruneFunctionInto` → `simplifyInstruction` → `haveNonOverlappingStorage`), with the two ranges fully overlapping and both objects captured | preserved: `MayOverlap` is true, so F6 folds and inserts the constraint; the layout separates the pair; frame unchanged |
| `#132085` (both reproducers) | exit 1 / clobbered with first-use on; exit 0 / intact with it off (frame 872 B → 1872 B) | 0 / intact, forced by M1 |
| `#45725` under `instsimplify` / `early-cse` | both fold, producing `f(true); f(false)` | no fold (F7): consistent under every admissible placement |
| SROA on address-observed allocas | already keeps the whole alloca (no field splitting) once an `icmp`/`ptrtoint` observes it; pure load/store allocas are promoted | same rule, stated as the design (`02` §2.6.4) |
| loop-local with taken address | alloca in the entry block, markers per iteration in the loop body | object + one range per iteration, exactly that shape |
| first-use-off frame bytes | 12 large TUs: 241 536 → 242 160 = **+0.258 %**, 9/12 files unchanged (a 21-TU run once measured +0.71 %; same order) | the model does not shrink declared ranges; frontends declare tighter scopes where they can (Julia, C++ temporaries) |

The only deliberate optimization loss is the `#34450` "unescaped alloca vs
arbitrary pointer" fold, which is unsound as implemented and dropped by F9; the
reported reproducer no longer manifests in this checkout for unrelated
loop-analysis reasons. The validation plan (`07` §7.7) re-runs all of the above
with the real implementation.

## 5.8 Constraint lifecycle

- **Created** by: mutating folds (F2/F6), the inliner (2.6.6), frontends (rare
  guarantees).
- **Never removed**: constraints are permanent while their objects exist, and
  an object with a constraint cannot be deleted (`02` §2.6.5).
- **Cost**: one constraint per folded comparison; a constraint stays if the
  folded value later dies (one slot). That is the price of having no commit
  partition and no erased-constant bookkeeping; it is paid only for folds that
  actually happened.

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
