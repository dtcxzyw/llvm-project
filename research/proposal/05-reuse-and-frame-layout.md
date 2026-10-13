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
  where the object's bits meet is an overlap. This dataflow is **the**
  definition of `MayOverlap`; layout, folds, the inliner and the V6 certificate
  all use it and nothing else.
- A per-pair 4-state product reachability (`opener(r2)` reachable from
  `opener(r1)` avoiding ends of `r1`, symmetrically, `O(V+E)` per pair) is
  strictly more precise; it is *not* the model's relation. It can be used for
  diagnostics ("this pair is separated only because the may-dataflow is
  conservative"), but a layout or certificate that used it while folds used the
  dataflow would be inconsistent, so the dataflow stays authoritative
  everywhere.

The model uses this conservative relation everywhere. The two dossier cases:

- `#132085` (loop-carried co-liveness, overlapping declared ranges) is exactly
  `MayOverlap`; the old `LiveInterval` heuristic could miss it, the dataflow
  cannot.
- `#169361` (overlap only in a never-executed block) is a genuine
  `MayOverlap`; if a fold used it, the fold added a constraint, so deleting the
  block changes nothing. If no fold used it, the layout simply re-evaluates.

## 5.3 The layout

Given the final IR:

1. compute `Separate` (M1 ∪ constraints ∪ distinct), per address space;
2. order objects deterministically (definition order; largest first for
   packing — size decides, definition order breaks ties);
3. place each object at the lowest aligned offset whose extent does not overlap
   any already-placed object it must be separated from; non-separated objects
   may overlap partially (packing small dead objects into large ones);
4. emit frame indices — no IR rewriting, no RAUW, no post-isel edits (this
   removes the `#46103` class).

Properties:

- **Cannot fail**: a fresh extent is always available (the frame grows).
- **Deterministic**: same IR → same layout. This is a *reproducibility*
  property, not a semantic one: every valid placement is a machine behaviour
  (`02` §2.5), so the layout is free to choose any of them; determinism keeps
  builds and tests comparable and is what the round-trip tests pin.
- **Frame size** = the aligned end of the last extent (plus the `stacksave`
  region and alignment padding); the V6 certificate reports it.
- **Frame size = f(Separate, sizes, alignments)**: the packing heuristic is the
  only quality knob; correctness is the exact `Separate` relation, re-checked
  by the V6 certificate. The certificate checks M1/M2/M4 only; it does not
  demand a particular packing, so a better heuristic can ship without touching
  the model.
- **No shrinking, ever**: the layout never narrows a range; declared lifetime is
  respected. This is the change that kills `#132085` by construction.
- Same-object offset observations (`02` §2.2.3) impose nothing on the layout;
  zero-size objects are placed at offset 0 and consume nothing.

## 5.4 Inlining

1. Clone objects and ranges; clone constraints with their operands.
2. Insert `frame.separate` for every cross-frame relation that would otherwise
   become co-locatable (2.6.6): comparisons of a cloned object against caller
   values, and address-observed cloned/caller pairs (conservative capture
   rule). Pairs already covered by `MayOverlap` (both live during the call)
   need nothing. Insert at the entry block; dedup by resolved pair; compute
   `MayOverlap` before insertion (it cannot change, `04` L8).
3. Ranges live at a return get an `end` per exit path (as today's inliner does
   for `lifetime.end`); if impossible (critical edges, `musttail`), leave the
   range live — a widening.
4. Objects whose callee had no explicit range get an explicit range for the
   inlined region (the faithful mapping of "one activation" to "one inlined
   region"), and, when that happens, all of the object's accesses are rewritten
   to the new range value — otherwise defined accesses become poison/UB (2.6.6).
5. `byval` storage and `sret` return slots that the inliner materializes in the
   caller get a range covering the inlined call region (or the implicit range).
   This is what keeps `&byval_arg != &callee_local` true after the merge: the
   byval storage is live across the whole region, so M1 separates it from every
   callee object that is live inside.
6. A constraint whose operands would no longer resolve uniquely after
   substitution (a `phi` of different objects) is rewritten to the resolved
   object or the inline declines; objects named by a constraint are never
   merged into one.

Stack-size properties:

- No compiler-invented marker *heuristics*: the ranges the inliner materializes
  are explicit IR values with exact endpoints, not per-pass marker matching,
  and there is no "degenerate slot" regime.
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
- **Identity merge**: same conditions as `02` §2.6.4 (both objects
  address-unobserved, `¬MayOverlap`, equal constant size); the survivor keeps
  its flags and gains `distinct` if the merged-away object had it; accesses are
  rewritten at the same constant offsets.
- **No sub-extent ranges**: lifetimes are per object; pieces of an object that
  need separate lifetimes are separate objects (created by the frontend or by an
  unobserved split). This keeps the range algebra trivial (no intra-object
  concurrency, no partial extents) and the verifier small.
- **MemCpyOpt**: copy elimination by range extension (always sound) or by
  removing unobserved objects; never by inserting an `end` inside a loop.

## 5.6 Coroutine frames

An object goes into the coroutine frame iff its **address lives across a
suspend point**: a range of the object spans the suspend, or a pointer/exposed
value derived from it is live before the suspend and the object has a live
range after it. This replaces the "presence of `lifetime.end`" heuristic
(`#88806`) with a syntactic query on the range structure. Once moved, the
object **leaves the stack model**: it is a heap-like coroutine-frame
allocation with a stable address, disjoint from the resumed stack frame (M3)
and from other live coroutine-frame allocations (allocation disjointness).
Its range ops are rebuilt only where opener and accesses land in the same
split function; otherwise they are dropped and the object value is the handle
(`02` §2.6.7). The relations of dropped constraints remain guaranteed
structurally by allocation disjointness, which is the same guarantee the
source's M3 gave.

## 5.7 Measured cost and first-hand experiments

Run in this checkout (`build/bin/{clang,llc,lli,opt}`; raw logs in
`work/review/ir-experiments.md`):

| Example | Today | ESC |
| --- | --- | --- |
| `research/problem/05` §5.1.1 `foo` (`z`,`x`,`y`, 4 KiB each) | **8200 B** with default *and* with `-stackcoloring-lifetime-start-on-first-use=0`; `-no-stack-coloring` gives 12288; coloring merges `z` with the declaration-disjoint `x`, `y` separate | 8192 B (two extents): `z`/`x` disjoint, `x`/`y` declared overlapping |
| inlined C++ self-assignment | the fold happens in the **inliner** (`CloneAndPruneFunctionInto` → `simplifyInstruction` → `haveNonOverlappingStorage`), with the two ranges fully overlapping and both objects captured | preserved: `MayOverlap` is true, so F6 folds and inserts the constraint; the layout separates the pair; frame unchanged |
| `#132085` (both reproducers) | exit 1 / clobbered with first-use on; exit 0 / intact with it off (frame 872 B → 1872 B) | 0 / intact, forced by M1 |
| `#45725` under `instsimplify` / `early-cse` | both fold, producing `f(true); f(false)` | no fold (F7): consistent under every admissible placement |
| SROA on address-observed allocas | already keeps the whole alloca (no field splitting) once an `icmp`/`ptrtoint` observes it; pure load/store allocas are promoted | same rule, stated as the design (`02` §2.6.4) |
| loop-local with taken address | alloca in the entry block, markers per iteration in the loop body | object + one range per iteration, exactly that shape |
| first-use-off frame bytes | 12 large TUs: 241 536 → 242 160 = **+0.258 %**, 9/12 files unchanged (a 21-TU run once measured +0.71 %; same order) | the model does not shrink declared ranges; frontends declare tighter scopes where they can (Julia, C++ temporaries) |

**Corpus measurement (first-hand; scripts `work/review/esc_layout.py`,
`esc_upgrade_layout.py`, `esc_corpus.py`, output `esc-corpus-run.txt`).**
14 clang `-O2` modules (`lib/Support` + `lib/IR`), 646 functions with stack
objects, each function compared against the surviving frame objects of its
post-`stack-coloring` MIR:

| corpus | alloca bytes | today (object frame) | ESC as written | ESC after `frame-upgrade` synthesis |
| --- | --- | --- | --- | --- |
| 646 functions / 14 modules | 90 419 | 85 392 | 85 856 (**+0.54 %**) | 83 056 (**−2.7 %**) |

"ESC as written" uses declared ranges only; a marker-free object keeps the
implicit whole-function range. "After upgrade" adds the synthesis of `07` §7.2
step 8: existing markers become ranges, and a marker-free object that is
address-unobserved gets a first-to-last-use range — the relation today's
first-use scheme computes, now written into the IR once. The unit is
object-frame bytes (surviving slots, aligned; spill slots and fixed objects
excluded); the packing heuristic moves this number, correctness does not.
The measured reason the synthesis is needed: today's `StackColoring` starts a
marker-free slot's lifetime at its first use (`StackColoring.cpp:604`), so
without it old marker-free modules would lose that reuse. Sizes come from the
IR type layout (padding-aware, no ABI corner cases) on the ESC side and from
the MIR frame objects on the today side.

The measured cost is not the whole story: the model deliberately gives up a
small, bounded set of optimizations. The complete list (this replaces the
earlier claim that `#34450` was the only loss):

| Deliberate loss / pessimization | Why | Bound / evidence |
| --- | --- | --- |
| `#34450`-family "unescaped alloca vs arbitrary pointer" folds | unsound as implemented (F9); the property belongs to the shared pointer model | the reproducer no longer folds in this checkout anyway |
| the 3-way merge of the `foo` example (`#143800`'s use-region answer: 1 extent) | `x`/`y` are declared-overlapping; shrinking an observed object's range is not allowed (2.6.3) | ESC 8192 B vs today 8200 B; the 4 KiB ideal needs new frontend declarations, not a compiler shrink |
| constant folds against `byval`/`sret`/argument storage before inlining (F5b) | the justification (different live activations, M3) is rewritten by inlining; preserving it would need constraints naming foreign pointers | the *relation* is still enforced (M3, then M1); only the constant is deferred to inlining; the measured sret shape is not folded today either |
| inliner constraints for address-observed, disjoint-range cloned/caller pairs | source inequalities must survive the merge (2.6.6) | minimal shape 1024 B → 2048 B; `captures(address)`/`nocapture` narrowing; unobserved objects keep full cross-call reuse |
| `performStackMoveOptzn`-style alloca merging | identity merge requires both objects unobserved **and** `¬MayOverlap` (2.6.4) | a merge of observed objects is exactly the unobservable/`#45725` hazard |
| field-level reuse inside an address-observed object | no sub-extents; object identity is atomic | today's SROA already refuses to split observed allocas (measured) |
| C23 "temporary need not be unique" objects | conservatively distinct while live; frontends may share when ranges are disjoint | frontend choice; no semantic loss |
| reuse for observed objects in old bitcode | the upgrader conservatively marks observed allocas `distinct` (`07` §7.2 step 5) | correctness over reuse in a compatibility path; quantified by the corpus run |
| one constraint slot per fold whose folded value later dies | constraints are permanent (2.6.5) | at most one slot per fold; no bookkeeping |

None of these changes a defined behaviour; each is either a sound pessimization
or a deferred fold. The validation plan (`07` §7.7) re-measures all of them with
the real implementation.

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
