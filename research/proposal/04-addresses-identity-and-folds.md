# 04 — Addresses, Identity, and Folds

## 4.1 The address algebra

For a pointer `p = Ptr(⟨inv, o, ι?, off⟩, a)` of the current activation:

```
addr(p) = Π(o).lo + off
```

All address observations are functions of the placement `Π`, which is chosen
once per activation. The facts an optimizer may use are exactly:

1. **Same object, same offset** (including the same SSA value, `gep(o,0)`,
   `bitcast`): `addr` equal. `icmp eq` → `true`.
2. **Same object, different in-bounds constant offsets**: `addr` different
   (`o` is one contiguous extent). `icmp eq` → `false`. *(AGS is conservative
   here: the middle end leaves this fold to late passes because an independent
   split of `o` would invalidate it; see 2.6.4.)*
3. **Different objects in different non-⊥ groups, or either `distinct`**:
   `addr` different in **every** valid placement (M2). `icmp eq` → `false` when
   the standard in-bounds side conditions hold.
4. **Objects of different storage classes** (frame object vs global, vs live
   heap allocation, vs dynamic alloca, vs `byval`/`dereferenceable` argument
   storage): `addr` different (M3 and the shared allocation rules). `icmp eq` →
   `false` under the same side conditions.
5. **Same group, or at least one object uncommitted**: no fact. The placement
   decides, consistently for the whole execution. `icmp` is not folded.
6. **`MayCollide` pairs**: never co-located (M1), so their addresses differ in
   every placement. This fact is used by the layout and the commit, and it is
   materialized as different groups before any fold consumes it (2.6.1); the
   verifier's V4/V6 and the commit guarantee that no fold can rely on a
   `MayCollide` relation that a later range change will remove (see 4.3).
7. **Zero-size objects**: no fact ("may not be unique", LangRef).
8. **Cross-`inv` pointers** (caller/callee, threads): different live frames are
   disjoint (M3), so `icmp` between a pointer into a live foreign frame and a
   pointer into this frame is `false`; but an address-only comparison with a
   *dead* frame is the shared model's business.
9. **Wildcards** (`inttoptr`): no fold. The integer's provenance is resolved by
   the shared wildcard rules; the placement says nothing about it.

The side conditions for 3/4/6 are exactly the ones `computePointerICmp` already
uses: both objects have known non-zero sizes, offsets are constants, the
distance between the offsets is smaller than the size of the object the offset
is measured from (`|o1-o2| < s1` or `< s2`), so one-past-the-end and
adjacency cases (C11 6.5.9p6, `#51912`/`#13879`) are not folded.

## 4.2 The fold matrix

`p`, `q` are pointers; `o1 = obj(p)`, `o2 = obj(q)` are the objects they derive
from (through `getUnderlyingObject`-style resolution of constant GEPs).

| # | Case | `icmp eq` | Relational (`ult`, …) | Justification | Stability |
| --- | --- | --- | --- | --- | --- |
| F1 | `p == q` (same SSA value) or same offset | `true` | by offsets | SSA/arithmetic | permanent |
| F2 | same object, constant offsets, different, in-bounds | deferred (2.6.4) | by offsets | object contiguity | deferred |
| F3 | `G(o1) ≠ G(o2)` both non-⊥, or `distinct(o1)`/`distinct(o2)`, in-bounds offsets | `false` | no fold (order is not committed) | M2/layout | permanent (groups only split) |
| F4 | object vs global / live heap / dynamic alloca / `byval`/`dereferenceable` arg | `false` | no fold | M3 + shared rules | permanent |
| F5 | same group or uncommitted, no other fact | no fold | no fold | placement-dependent; result is whatever `Π` says, consistently | — |
| F6 | may-collide pair (before the commit) | no fold until committed | no fold | the fold would be correct today but could be invalidated by a later shrink; the commit materializes it as F3 first | — |
| F7 | either operand is `null` | `false` (non-null object) | existing rules | — | permanent |
| F8 | zero-size object | no fold | no fold | may not be unique | — |
| F9 | wildcard / unknown provenance | no fold | no fold | shared model | — |
| F10 | comparison of `ptrtoint` values | identical to F1–F9 after re-fusion; a pass may re-fuse only if it then applies the same rule | same | `ptrtoint` is the address | permanent |

Consequences:

- **Every fold is a consequence of a committed fact.** No fold writes IR state.
- **A fold can only be conservative**: F3/F4 require *more* separation, never
  less; the commit never coarsens; splits only add separation. Therefore the
  justification of any performed fold remains true for the rest of the
  compilation.
- **The "fold only for overlapping lifetimes" rule of the project is the default
  policy**: `frame-commit` puts every **fold-relevant** pair — one that
  `MayCollide` *and* that a live comparison compares — in different groups; a
  `MayCollide` pair that no comparison uses is left uncommitted (M1 still keeps
  the layout from co-locating it while the overlap lasts, and the storage comes
  back once the overlap disappears); objects untouched by fold-relevant
  conflicts stay uncommitted (wildcard). Folds therefore fire for: fold-relevant
  overlapping pairs (F3, and the fact is the committed group difference),
  frontend-requested separations (F3), cross-class pairs (F4), and pure
  arithmetic (F1). Non-overlapping pairs are never separated for folding: they
  conflict with nobody and stay uncommitted by default, so they may or may not
  be equal at run time and every observation reads the same placement. An
  optional cost-modeled "separate fold-valuable disjoint pairs" policy exists
  and is sound, but it is not the default (`05` §5.3).

## 4.3 Stability: lemmas

**L1 (one address state).** The placement `Π` is chosen at R-ENTRY and never
changes during the activation. Every observation — `icmp`, `ptrtoint`,
`ptrtoaddr`, integer arithmetic, `memcmp`, a comparison inside an opaque callee,
repeated evaluation in a loop — reads `Π`. Therefore repeated observations of
"the same comparison" cannot disagree within an execution. This is the property
whose violation is the whole Class A catalogue.

**L2 (folds read invariant facts).** F3/F4 use `G(o1) ≠ G(o2)`, `distinct`, and
storage-class disjointness. By 2.6.6, groups can only be split or assigned to
uncommitted objects (never merged, never moved between groups), `distinct` is
monotone, and M3 is an axiom. Hence the premises of performed folds are
monotone.

**L3 (no fold-created state).** A fold replaces an `icmp` by a constant; it
does not add a tag, a marker, a group or a side table. There is nothing for a
later canonicalization to delete (the failure mode of `#131927`) and nothing
that depends on code that may be deleted (the failure mode of `#169361`).

**L4 (the commit is a refinement, and folds are gated on it).** Before the
commit, no object gains or loses a fact (uncommitted objects can be co-located
with anything non-distinct). The commit removes co-location freedom. Folds
against uncommitted objects are not performed (F5). Therefore performing the
commit before folding is safe, and re-running the commit later for new objects
cannot invalidate anything.

**L5 (range changes cannot break committed facts).** F3/F4 do not mention
ranges or liveness. Extending a range adds `MayCollide` constraints (the layout
separates them; no group changes, no fold lost). Shrinking a range can remove
`MayCollide` relations, but folds do not read `MayCollide`: a fold that
*needed* the colliding pair has been materialized as different groups by the
commit before the fold was performed. (This is the precise fix for the
`#131927` mechanism: the empty-pair deletion can no longer invalidate a fold
because the fold's premise is the group, not the pair of overlapping ranges.)

**L6 (splits preserve object facts).** A sub-extent split leaves the object and
its groups unchanged. An independent split is allowed only for unobserved
objects (whose address relations no surviving observation connects), and pieces
get fresh groups, which can only add separation. Same-base folds (F2) are
deferred until after splitting decisions, so the one fold that depends on
object identity cannot be erased before the identity could change.

Together: *for every fold performed by any pass, the folded constant is true in
every valid placement of the final program.* This is the exact property the
current model lacks, and it is established without any pass obligation of the
form "remember to add a fact".

The residual risky spots, and why they are safe:

- **The inliner's cross-frame rule (2.6.7)** is a pass obligation, but it is
  pessimization-only: a wrong (too aggressive) merge can turn a formerly
  forced-false comparison into placement-dependent equality. Two safeties: the
  inliner can always use a fresh group, and `-verify-frame-folds` detects a
  folded constant whose justifying cross-frame separation was consumed. The
  decision is local (the inliner knows the groups it maps) and the fallback is
  free.
- **Independent splits/merges (2.6.4/2.6.5)** are pass obligations with the same
  character: the fallback (keep the object, use sub-extents) is always
  available, and the deferred F2 fold keeps the observation visible.
- **A pass that merges two non-⊥ groups** would be unsound; there is no API for
  it, no optimization is enabled by it, and `-verify-frame-groups` catches it.

## 4.4 Consistency of all observation channels

| Channel | What it reads | Agreement |
| --- | --- | --- |
| `icmp eq/ne` | `addr` | by definition |
| `icmp ult/...` | `addr` | same |
| `ptrtoint`, `ptrtoaddr` | `addr` | the same number |
| integer arithmetic/comparison | those integers | ordinary integer semantics on one number per pointer per execution |
| `memcpy` of pointer bytes, later `load`+`inttoptr` | the bytes of `addr` | `inttoptr` re-materializes the same address; access rights follow `ξ` |
| `memcmp` of copied addresses | the bytes | same |
| hashing a pointer (`HashMap<*T>`) | the integer | same |
| a comparison inside an opaque callee | `Π` via the passed values | same |
| repeated evaluation in a loop | `Π` | same |

There is no second source of truth: the current contradictions (`u == v` false
while `u - v == 0`; `a == b` disagreeing with `(usize)a == (usize)b`; two loads
folding differently) cannot be constructed because every channel is a function
of one placement, and folds are functions of committed separation that the
placement must respect.

## 4.5 The catalogue of `03`, class by class

Notation: "F#" refers to the fold matrix, "M#" to placement validity.

| Class / item | Mechanism under AGS |
| --- | --- |
| **A1 `#45725`** | `@compare` and the direct `icmp` read the same `Π`; the direct `icmp` folds only if the commit separated the objects, and then M2 makes `@compare` return `false` as well. The mixed `f(true); f(false)` output is impossible. *(Verified today: the mixed output still occurs; AGS removes both the fold-on-uncommitted and the co-location inconsistency.)* |
| **A2 rust#107975** | Two scoped arrays: the commit merges them by default (no `MayCollide`, no frontend request) → no fold; one placement ⇒ integer and pointer observations agree. A frontend/opt-in separation would fold the comparison to `false` and force the placement to match. Never mixed. |
| **A3/A4/A5 `#43687`, C11 arithmetic, memcmp** | One placement: `u==v`, `u-v`, `!=`, memcmp and the pointer comparison all agree. The integer values are never folded against each other by "alloca identity"; only F3/F4 folds exist and they imply the integer relation. |
| **A6 `#60696`** | `ptrtoint` values are `addr`; the re-fused pointer comparison follows F1–F10; equivalently the integer comparison. No divergence. |
| **A7 `#34450`, rust#130388, `#54002`** | The "unescaped alloca vs arbitrary pointer" fold is not performed (F9): the address may legitimately be one of the enumerated values. The scanning loop runs and finds the real address. (This is a deliberate loss; see `08`.) |
| **B1 `#132085`** | Overlapping ranges ⇒ `MayCollide` ⇒ M1 (never co-located) and the commit separates them; the clobbering store is impossible. The `first-use` shrink is deleted. |
| **B2 `#126252`/`#99887`** | No IR-level slot remapping exists; the layout never rewrites pointer values; DSE deleting a store cannot change the object's address facts. |
| **B3 `#95630`** | A pointer captured while live, compared after `end`: the comparison reads `Π`; whether the object was merged with another is a committed fact, and every observer reads it. The marker's position relative to the comparison is irrelevant. |
| **B4 `#57725`** | `ptrtoint` round trips are bytes of one `Π`. |
| **B5 LICM past markers** | Moving a comparison is legal (address computation) and cannot change its value; moving a *store* outside a live range is UB and the pass must query the range (exact operand-defined query). |
| **C1 `#131927`** | Empty-pair deletion: deleting a range cannot change any group or any committed separation; a fold's premise is not the pair. Hence the transform is harmless (and if the range still had accesses, deleting it is not legal). |
| **C2 `#169361`** | The commit separates may-colliding pairs regardless of reachability of the overlap; a fold on them is stable. If not committed, no fold; the `assume` handles the equal case as UB. |
| **C3 `#194940`/`#132952`** | `frame.range` is a byte-exact reset/clobber on the object's extent; a hoisted load from before the opener is poison (R-LOAD). No marker may-alias games. |
| **C4 `#51838`** | Store promotion must check that a live range covers the store's point; the query is exact (operand-defined). The model records stores outside ranges as UB. |
| **C5 `#66403`** | MemCpyOpt needs no `end` insertion: a second live period is a second `frame.range`; extension is legal; shrinking requires the 2.6.3 proof. |
| **C6 pass-order sensitivity** | Address facts do not depend on range positions; the only order-sensitive fact is the group partition, which is monotone. |
| **D1 `#28641` `goto` over a declaration** | A declaration bypassed by `goto` is emitted as an object with an implicit whole-function range (or with an opener at the block entry); both are defined, no CFG surgery. |
| **D2 inlining** | 2.6.7: fresh/injectively remapped groups; one `end` per exit; no degenerate-slot regime. |
| **D3 C++ temporaries** | Expressibly precise: a temporary is an object plus one range at the full-expression; the D74094 marker-blocker disappears. |
| **D4 Julia `start`-only** | The frontend declares the range it wants (opener at first use, ends at last use) instead of relying on a backend shrink; GC-frame liveness is a direct query. |
| **E `#51912`/`#13879` one-past-the-end** | Folds exclude the adjacency cases (in-bounds side conditions); adjacency at run time is placement-dependent but consistent. |
| **E `bz47090` `unnamed_addr`** | Unchanged; the same one-way rule is AGS's group monotonicity. |
| **E `#46103`** | `StackColoring` is deleted; the layout never mutates IR. |
| **E `#167733`/`#151785`** | `frame.end` takes the range value directly; a pass cannot turn it into a phi or another object's value (V3). |
| **E `#211179`** | `frame.end`/`frame.range` are side-effecting and not moved; no machine-level lifetime movement is needed for correctness. |
| **E `#191909`** | `frame.range` resets contents structurally; mem2reg's `store undef` patch is not needed. |
| **E `#160640`, `#149310`** | Passes that cannot preserve a range *drop* it (widening, sound) instead of dropping an address fact (which AGS never asks them to). |
| **E `#196468`/`#196542` `setjmp`** | R-LONGJMP: fixed `Π`; conservative may-live at `returns_twice` calls. |
| **E `#16467` marker invisibility** | No marker matching exists; range operands are direct. |
| **F `#3733`, `#10493`, `#47253`** | Reuse is the group partition + layout; markers no longer block mem2reg/SROA; the inliner needs no alloca-merging hack. |

## 4.6 What replaces the current fold implementations

- `haveNonOverlappingStorage` (InstructionSimplify): replaced by F3 (groups /
  `distinct`) and F4 (storage classes). The lifetime-blind alloca-alloca case
  (`Return false` for any two allocas) is *gone*: it is replaced by the
  committed partition, which is what the check lacked.
- `foldAllocaCmp` (InstCombine): its sound half (allocation vs allocation with a
  committed separation) is F3; its "unescaped alloca vs arbitrary value" half is
  dropped (F9) because the syntactic proxy is not semantics (`#34450`).
- `computePointerICmp`'s offset/size logic is kept as the side conditions of
  F3/F4; the `stackrestore` hole is closed by restricting F3/F4 to static
  objects.
- `isAllocDisjoint`/`isAllocLikeFn` reasoning stays for the *shared* model's
  cross-class facts (F4); `#54002`'s consistency requirement is the shared
  model's business and is not made worse.
- `icmp` of `ptrtoint` results: the re-fusion path (A6) is legal and consistent
  because both sides read the same committed facts.
