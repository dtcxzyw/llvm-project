# 04 — Addresses, Identity, and Folds

## 4.1 The address algebra

For a pointer `P = Ptr(⟨inv, o, ι?, off⟩, a)` of the current activation,
`addr(P) = Π(o).lo + off`. The facts an optimizer may use:

1. **Same value / same constant offset** (including `gep(o,0)`, `bitcast`):
   equal. `icmp eq` → `true`.
2. **Same object, different constant offsets**: different (one contiguous
   extent). Foldable, but the fold must record the relation with a
   `frame.separate` constraint (it is the observation that later blocks
   independent splits, 2.6.4).
3. **A `frame.separate` constraint covers the pair**: different in every valid
   placement. `icmp eq` → `false` under the in-bounds side conditions.
4. **`distinct(o)`**: `o` differs from every other object. Same fold.
5. **Cross storage class against a permanent class** (globals, live heap
   allocations with allocation-disjointness, dynamic allocas): different (M3 and
   the shared allocation rules). Argument storage (`byval`, `dereferenceable`)
   is *not* folded here: inlining turns it into a frame object with no trace
   (2.6.1 rule 3).
6. **`MayOverlap(o1,o2)`**: different in every valid placement (M1). A
   *mutating* fold may convert this into fact 3 and fold; a read-only query may
   not fold on it (the overlap could disappear later; the constraint makes it
   permanent).
7. **Otherwise**: no fact; the placement decides, consistently for the
   execution. No fold.
8. **Zero-size objects**: no fact ("may not be unique").
9. **Wildcards (`inttoptr`)** and dynamic allocas: no fold.
10. **Cross-frame (live)** pointers: different frames are disjoint (M3), but a
    comparison involving a dead frame is the shared model's business.

The side conditions of 3–6 are the existing `computePointerICmp` ones: known
non-zero sizes, constant offsets, and a distance smaller than the object size
(so one-past-the-end and adjacency cases are not folded).

## 4.2 The fold matrix

`p`, `q` are pointers, `o1`/`o2` the objects they derive from.

| # | Case | `icmp eq` | Relational | Action | Stability |
| --- | --- | --- | --- | --- | --- |
| F1 | same value / same offset | `true` | by offsets | none | permanent |
| F2 | same object, different constant offsets | `false` | by offsets | **insert `frame.separate(p,q)`** | permanent |
| F3 | constraint covers the pair | `false` | no fold | none | permanent |
| F4 | `distinct(o1)` or `distinct(o2)` | `false` | no fold | none | permanent (monotone) |
| F5 | cross class against a permanent class (global / live heap / dynamic alloca) | `false` | no fold | none | permanent (M3 axiom) |
| F5b | object vs `byval`/`dereferenceable` argument storage | no fold | no fold | deferred: after inlining it is F6/F3 with a real object | — |
| F6 | `MayOverlap(o1,o2)` (no F3) | `false` | no fold | **mutating fold inserts `frame.separate`** | permanent |
| F7 | otherwise (disjoint ranges, no constraint) | no fold | no fold | none | — |
| F8 | zero-size | no fold | no fold | — | — |
| F9 | wildcard (`inttoptr`) / unknown provenance | no fold | no fold | — | — |
| F10 | `ptrtoint` comparisons | as F1–F9 after re-fusion | same | same | permanent |

Consequences:

- **A fold is never performed without a permanent justification.** F1 is
  arithmetic; F3/F4/F5 read existing facts; F2/F6 write the fact they need. No
  fold depends on a revocable liveness relation.
- **The project rule is the default**: folds to `false` happen exactly when the
  ranges may overlap (F6) or when a commitment already exists (F3/F4/F5) or for
  same-object offsets (F2). Disjoint-range pairs are not separated, are not
  folded, and may share.
- **Relational comparisons are never folded across objects** (order is not
  committed).

## 4.3 Stability lemmas

**L1 (one address state).** `Π` is chosen at entry and never changes. Every
channel (`icmp`, `ptrtoint`, `ptrtoaddr`, integer arithmetic, `memcmp`, opaque
callees, repeated evaluation) reads it, so repeated observations agree.

**L2 (constraints are permanent).** `frame.separate` is side-effecting, never
removed by simplification, and has no positional semantics; cloning, hoisting,
sinking and deduplication preserve it. `distinct` is monotone. Hence every fold
performed by F2/F6 keeps its justification forever.

**L3 (folds read or write only explicit facts).** F1/F3/F4/F5 read; F2/F6 write
one instruction. There is no hidden state, no marker to move, no partition to
re-commit. `#131927` (deleting an empty range pair) and `#169361` (deleting a
dead overlap path) cannot invalidate a fold, because range structure is not a
fold justification.

**L4 (range changes never weaken an existing constraint).** Extending or
deleting ranges, and shrinking them under the conditions of 2.6.3, changes
`MayOverlap` for *future* folds and the layout's merge opportunities, but never
affects an existing `frame.separate`. A future fold that needs a vanished
overlap simply does not happen (F7); if it happens, it writes its own
constraint. Shrinking is separately constrained: it must keep every surviving
observation's forced separation (2.6.3 condition 2).

**L5 (splits cannot erase observations).** A constraint is an operand use of
both objects; independent splits and identity merges require an
address-unobserved object, and a constraint makes the objects observed. The
same-object offset fold (F2) therefore cannot be invalidated by a later split:
the split is blocked while the constraint exists.

**L6 (inlining).** Constraints clone with their operands; the cross-frame rule
(2.6.6) adds constraints where inlining would otherwise make a forced
inequality co-locatable. This is the only pass obligation that can be violated
without an immediate local symptom, so it has a debug checker (§3.5).

Together: *for every folded constant in the final program, M1/M2 of the final
placements force it to hold.* The chain "fold → constraint" is explicit and
local; nothing an optimizer does later can weaken it.

## 4.4 Consistency of all observation channels

| Channel | What it reads |
| --- | --- |
| `icmp` (all predicates) | `addr` |
| `ptrtoint`/`ptrtoaddr` | `addr` |
| integer arithmetic/comparison | those integers |
| `memcpy`/`memcmp` of pointer bytes | those bytes |
| hashing a pointer | the integer |
| an opaque callee | the placement, through passed values |
| repeated evaluation in a loop | the same `Π` |

`u == v`, `u - v == 0`, `(usize)a == (usize)b`, `memcmp` and pointer
comparisons cannot disagree: there is one placement, and every fold is justified
by a constraint the placement must respect.

## 4.5 The catalogue of `03`, class by class

| Class / item | ESC outcome |
| --- | --- |
| **A1 `#45725`** | Ranges disjoint → no fold (F7); all observers read one `Π`: never `f(true); f(false)`. With a frontend constraint, all observers see `false`. |
| **A2 rust#107975** | Same: disjoint scopes share freely; pointer and integer observations agree. |
| **A3/A4/A5 `#43687`, C11 arithmetic, memcmp** | One placement; integer and pointer views agree. |
| **A6 `#60696`** | `ptrtoint` values and re-fused comparisons read the same facts. |
| **A7 `#34450`** | No guessing folds (F9); the scanning loop finds the real address. |
| **B1 `#132085`** | `MayOverlap` → M1 separates; a fold adds the constraint; first-use shrink deleted. |
| **B2 `#126252`/`#99887`** | No slot remapping; DSE does not change address facts. |
| **B3 `#95630`** | A dead-range comparison reads the placement; constraints make the pair's relation explicit and stable. |
| **B4 `#57725`** | `ptrtoint` round trips are bytes of one `Π`. |
| **B5 LICM past markers** | Comparisons may move freely; stores leaving a live range are UB and must be prevented. |
| **C1 `#131927`** | Deleting an empty range pair cannot invalidate a fold (L3). |
| **C2 `#169361`** | The fold writes its own constraint (2.8.3); dead-path deletion cannot remove it. |
| **C3 `#194940`/`#132952`** | `frame.range` resets the object; hoisted loads from dead regions are poison. |
| **C4 `#51838`** | Store promotion must query liveness; stores outside ranges are UB. |
| **C5 `#66403`** | MemCpyOpt extends ranges; no `end` insertion in loops. |
| **C6 pass-order sensitivity** | Address facts do not depend on range positions. |
| **D1 `#28641`** | Bypassed declarations use the implicit whole-function range. |
| **D2 inlining** | Clone + constraints for cross-frame comparisons; one end per exit. |
| **D3 C++ temporaries** | Expressible with precise ranges; the D74094 blocker disappears. |
| **D4 Julia** | Frontend declares use-region ranges; no backend shrink. |
| **E `#51912`/`#13879`** | Adjacency excluded by the in-bounds side conditions; consistent at run time. |
| **E `bz47090`** | Unchanged (globals). |
| **E `#54002`** | Heap-side consistency; out of scope. ESC supplies the stack half (`distinct`/constraints); the heap fold's commitment problem stays with the shared model. |
| **E `#37090`** (struct-return address escape) | Objects have stable addresses; constraints pin relations the source forces. |
| **E `#141892`** (speculated load of a dead object) | Poison-load rule preserved; speculation legal. |
| **E pgrx#1514** | Same class as A2 (integer/pointer inconsistency); fixed by one placement. |
| **E `#87446`, `#53978`, `#39573`, `#47253`** | Stack-size wishes; addressed by frontend-declared ranges and the layout, bounded by the measured numbers (`05` §5.7). |
| **E `#46103`** | Coloring is deleted; the layout mutates no IR. |
| **E `#167733`/`#151785`** | `frame.end` takes the range value directly (V3). |
| **E `#211179`** | Range ops are side-effecting and need no machine-level movement. |
| **E `#191909`** | The range opener resets contents structurally. |
| **E `#160640`/`#149310`** | Passes that cannot keep a range drop it (widen) instead of dropping a semantic fact. |
| **E `#196468`/`#196542`** | Fixed `Π`; conservative may-live at `returns_twice`. |
| **E `#16467`** | No marker matching; operands are direct. |
| **F `#3733`, `#10493`, `#47253`** | Reuse is the layout over ranges; no inliner alloca-merging hack. |

## 4.6 Implementation of the fold discipline (code-level)

The discipline of 2.6.1 has a concrete architecture, derived from a full audit
of the pointer-comparison fold sites in this checkout (~55 sites / ~70 call
sites; the complete table is `work/review/fold-sites.md`):

- **One funnel for the simplifier family.** All pointer-pair constants produced
  by `simplifyInstruction`/`simplifyICmpInst` flow through
  `InstructionSimplify.cpp`'s `computePointerICmp` (one caller,
  `simplifyICmpInst`) and through `isKnownNonEqual` /
  `isNonEqualPointersWithRecursiveGEP` (`ValueTracking.cpp`). The query gains an
  optional **constraint emitter** (an `IRBuilder` + `MayOverlap` oracle):
  - *read-only consumers* (plain analyses, `SimplifyQuery` without the emitter)
    decline every fold that would need a commitment (the lifetime-blind
    alloca-alloca case, same-object offsets);
  - *mutating consumers* (InstCombine, and the **inliner**, which is where the
    measured C++ self-assignment fold actually happens:
    `CloneAndPruneFunctionInto` → `simplifyInstruction` →
    `haveNonOverlappingStorage`) pass the emitter, which inserts
    `frame.separate` for the F2/F6 fold.
- **Sites that bypass the funnel** and must be converted explicitly:
  `InstCombineCompares.cpp`'s `foldAllocaCmp` (its guess half is deleted),
  `foldGEPICmp` / `transformToIndexedCompare` (same-object offsets insert an
  offset observation), and `InstructionCombining.cpp`'s `visitAllocSite` (it
  currently sets equality icmps as a side effect of deleting an alloca; the
  alloca case is dropped, the `malloc`/`noalias` cases follow the shared model).
- **ScalarEvolution paths** (`IndVarSimplify`, `SimplifyIndVar`) are separate
  consumers; they get the same two-mode treatment (analysis: decline;
  transformations: commit).
- **Cross-class folds** (`isAllocDisjoint`/`isAllocLikeFn`) are kept only for
  the permanent classes (F5) and follow the shared model for heap;
  `byval`/`dereferenceable` argument folds are dropped (F5b).
- **Integer re-fusion** (A6) is legal and consistent, because both sides read
  the same constraints and placement; a re-fusing pass must go through the same
  emitter when it concludes a constant.

This makes the discipline structural (the emitter is the only place that can
return a constant for a stack-object pair) instead of a per-pass memory
obligation; the instrumented `-verify-frame-folds` (`03` §3.5) checks it.

- `haveNonOverlappingStorage`: the lifetime-blind alloca-alloca case is replaced
  by F3/F6 (constraint or `MayOverlap` + constraint); the cross-class cases by
  F5.
- `foldAllocaCmp`: its sound half is F6; its "unescaped alloca vs arbitrary
  value" half is dropped (F9).
- `computePointerICmp` offset/size logic: kept as the side conditions.
- `isAllocDisjoint`/`isAllocLikeFn`: kept for the shared-model cross-class
  facts; `#54002` stays a heap-side consistency issue.
