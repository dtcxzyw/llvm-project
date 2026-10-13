# 04 — Addresses, Identity, and Folds

## 4.1 The address algebra

Every stack pointer resolves syntactically to a **(root site, constant
offset)** pair:

```
resolve(p) -> { (root, off), ... } | unknown
  p is the result of frame.local T [, renew(q)]:
      if the instruction is a root:      { (site, 0) }
      if it is a renewal:                resolve(operand) + the renewal's base
  p is a bitcast / identity ptrmask of p'     -> resolve(p')
  p is a getelementptr / ptradd of p' by k    -> { (o, off + k) }
  p is a phi/select whose arms all resolve    -> the union over arms
  otherwise                                   -> unknown (foreign)
```

Renewals resolve through their operand: a renewal is never a root of its own.
`addr(p) = Π(root).lo + off`.

Facts an optimizer may use:

1. **Same root, same offset** (including two instances of one site, a stale
   and a fresh handle, and sibling renewals at equal addresses):
   `icmp eq` → `true`, `icmp ne` → `false`. Pure arithmetic, no side
   conditions (equal constant offsets are the same address).
2. **Same root, different constant offsets**: different (the root is one
   contiguous extent). `eq`→`false`, `ne`→`true`, relational predicates by
   offsets. Pure arithmetic; no side conditions.
3. **Different roots with `Overlap`**: different in every valid placement
   (M1) **provided both derived pointers are in bounds** of their roots'
   extents (`0 ≤ off`, `off + access size ≤ extent`; one-past-the-end and
   out-of-bounds derived addresses are excluded, because an extent's
   neighborhood is not protected by M1). In bounds: `eq`→`false`, `ne`→`true`;
   order does not fold.
4. **Different roots without `Overlap`**: no fact — the layout may co-locate
   them; `eq`/`ne`/relational do not fold.
5. **`distinct`**: a distinct root differs (in bounds) from every other site;
   against a dead foreign pointer there is no fact (language-indeterminate).
6. **Cross storage class against a permanent class** (globals, live heap
   allocations with allocation-disjointness, dynamic allocas): `false`
   (in bounds). Foreign argument storage (`byval`, `sret`, plain arguments) is
   deferred to inlining, where the same comparison becomes roots of one
   function and folds by 3.
7. **`poison`** operands: the comparison is `poison`. `undef` is the shared
   model's `undef` (a poison-like wildcard): no stack fact is drawn from it.
8. **Zero-size, unknown provenance, vector comparisons**: no fold.

No fact here is an approximation. `Overlap` is the exact relation of `01`
§1.4; a comparison folds exactly when the program's own semantics forces the
answer in every placement.

## 4.2 The fold matrix

`p`, `q` resolve to `(r1,o1)`, `(r2,o2)`.

| # | Case | `icmp eq` | `icmp ne` | Relational | Action |
| --- | --- | --- | --- | --- | --- |
| F1 | same root, same offset | `true` | `false` | by offsets | none |
| F2 | same root, different constant offsets | `false` | `true` | by offsets | none |
| F3 | different roots, `Overlap` (both in bounds) | `false` | `true` | no fold | none |
| F4 | different roots, `¬Overlap` | no fold | no fold | no fold | none |
| F5 | `distinct` root vs another site (in bounds) | `false` | `true` | no fold | none |
| F5c | cross-class permanent (global / live heap / dynamic alloca, in bounds) | `false` | `true` | no fold | none |
| F5b | foreign storage (`arg`, `byval`, `sret`, unknown / dead foreign) | no fold | no fold | no fold | deferred to inlining |
| F6 | `poison` operand | `poison` | `poison` | `poison` | none |
| F7 | `phi`/`select` arms | fold iff **all** arms agree by F1–F5c | same | same | none |
| F8 | `ptrtoint`-based comparison | as F1–F7c after re-fusion, only when the re-fused pointers are in bounds | same | same | none |
| F9 | out-of-bounds / one-past / zero-size / vector / unknown | no fold | no fold | no fold | none |

Consequences:

- **Pure**: no case writes an instruction. Read-only analyses may fold.
- **Complete for the language's guarantee**: a pair that can be live together
  is separated in every placement (M1), so its in-bounds comparisons fold; a
  pair that never can be is not folded.
- **Conservative exactly where addresses leave the extents**: M1 protects
  extents, not their neighborhoods, so out-of-bounds derived pointers never
  fold (`computePointerICmp`'s in-bounds guard is retained verbatim).
- **Stable**: see L4 (`02` §2.6).
- **Order is never committed across roots**.

## 4.3 Stability of folds (why no witness is needed)

The possible objections and their answers:

1. *"A later pass can shrink a scope so the `Overlap` disappears."* Shrinking
   requires the site to be **address-unobserved** (`02` §2.4.3). If any
   instruction still observes the pair (compares, `ptrtoint`s, captures, stores
   a handle), both sites are observed and neither can be shrunk; `Overlap` can
   only grow through extensions. If no such instruction survives, the relation
   the fold replaced is unobservable, so the folded value cannot contradict
   anything.
2. *"A later pass can split the root, so same-root offsets change."* Splitting
   requires the site to be address-unobserved; the folded comparison's
   operands were handles of that site, so if any use of them survives, the site
   is observed and cannot be split; if none survives, the offsets are
   unobservable.
3. *"A later pass can introduce new observations."* No transformation creates
   a comparison of two existing pointer values; an `icmp` decomposition
   presupposes the original comparison, `ptrtoint`-refusion re-reads an
   existing exposure, and SCEV combines only existing facts. Each of those
   presupposes an observation, which blocks the above rewrites (L4).
4. *"Two surviving comparisons could disagree."* Any surviving comparison of
   the pair uses both roots, so both are observed; the relation is preserved;
   both read the same placement.

## 4.4 Consistency of all observation channels

| Channel | What it reads |
| --- | --- |
| `icmp` (all predicates) | `addr` |
| `ptrtoint` / `ptrtoaddr` | `addr` |
| integer arithmetic/comparison | those integers |
| `memcpy`/`memcmp` of pointer bytes | those bytes |
| hashing a pointer | the integer |
| an opaque callee | the placement, through passed handles |
| repeated evaluation in a loop | the same `Π` |

There is one placement per activation and every fold is an exact fact of it, so
`u == v`, `u - v == 0`, `(usize)a == (usize)b`, `memcmp` and pointer
comparisons cannot disagree.

## 4.5 The catalogue of `research/problem/03`, class by class

| Class / item | SL outcome |
| --- | --- |
| **A1 `#45725`** | `¬Overlap` → no fold; all observers read one `Π`: never `f(true); f(false)`. |
| **A2 rust#107975** | same: disjoint scopes share; pointer and integer observations agree. |
| **A3/A4/A5 arithmetic/memcmp** | one placement; the channels agree. |
| **A6 `#60696`** | `ptrtoint` values and re-fused comparisons read the same facts. |
| **A7 `#34450`** | no guessing folds (F9); the scanning loop finds the real address. |
| **B1 `#132085`** | `Overlap` → M1 separates; no pass may end a scope earlier (address-observed); first-use merge deleted. |
| **B2 `#126252`/`#99887`** | layout never remaps addresses; DSE cannot change address facts. |
| **B3 `#95630`** | a dead-scope comparison reads the placement; no fold claims more. |
| **B4 `#57725`** | `ptrtoint` round trips are bytes of one `Π`. |
| **B5 LICM past ends** | comparisons may move; a store leaving a live scope is UB and is prevented. |
| **C1 `#131927`** | deleting a pair is a shrink (2.4.3); folds are exact stale facts and no observer can contradict them. |
| **C2 `#169361`** | a no-execution "overlap" is not an `Overlap`; if it is, the fold is exact and deleting the block is rejected/keeps both sites observed. |
| **C3 `#194940`/`#132952`** | the opener resets; hoisted loads out of a scope are poison. |
| **C4 `#51838`** | store promotion queries liveness; stores outside scopes are UB. |
| **C5 `#66403`** | MemCpyOpt extends scopes; no end insertion in loops. |
| **C6 pass-order sensitivity** | no IR state depends on pass order: the facts are functions of the final CFG (scope positions are inputs, not hidden state). |
| **D1 `#28641`** | bypassed declarations use the explicit entry scope. |
| **D2 inlining** | scope extension preserves cross-frame facts (`02` §2.4.5). |
| **D3 C++ temporaries** | one site per full-expression; the D74094 blocker disappears. |
| **D4 Julia** | frontend declares use-region scopes; no backend shrink. |
| **E adjacency `#51912`/`#13879`** | one-past-the-end cases excluded by the in-bounds side conditions; consistent at run time. |
| **E `#54002`** | heap-side consistency; out of scope (shared model); SL supplies the stack half. |
| **E `#37090`** | sites have stable addresses; observations pin relations. |
| **E `#141892`** | poison-load rule preserved; speculation legal. |
| **E stack-size wishes** | reuse is the exact `Overlap`-free layout; measured in `06`. |
| **E `#46103`** | the layout mutates no IR. |
| **E `#167733`/`#151785`** | `frame.end` takes the handle directly (V2). |
| **E `#211179`** | scope instructions need no machine-level movement. |
| **E `#191909`** | the opener resets contents structurally. |
| **E `#160640`/`#149310`** | passes that cannot keep a scope widen (delete ends) instead of dropping a semantic fact. |
| **E `#196468`/`#196542`** | fixed `Π`; conservative `returns_twice` handling. |
| **E `#16467`** | no marker matching; handles are direct. |
| **F `#3733`/`#10493`/`#47253`** | reuse is the layout over scopes; no inliner alloca-merging hack. |
| **`#230810`** | exposures record instance tokens; a stale integer admits nothing (R-INTTOPTR). |

## 4.6 Implementation of the fold rule (code level)

The old two-mode funnel and its constraint emitter are gone: a fold reads exact
facts and writes nothing.

- `InstructionSimplify`'s pointer path (`computePointerICmp`,
  `haveNonOverlappingStorage`, `isKnownNonEqual`,
  `isNonEqualPointersWithRecursiveGEP`) is replaced by:
  - `resolve` to `(root, offset)` (def-use chain through casts, constant GEPs,
    `phi`/`select`; no memory, no calls);
  - same root → offset arithmetic (both read-only and mutating consumers);
  - different roots → one `Overlap` query (cached function analysis);
    positive → `false`; negative → no fold.
- `foldAllocaCmp` is deleted (its "unescaped alloca vs arbitrary value" half is
  not a fact of the model; F5b/F9).
- `foldGEPICmp`/`transformToIndexedCompare` become the same-root offset rule.
- `visitAllocSite`'s alloca case becomes "the site is deletable when it has no
  uses"; no equality icmps are invented.
- The full inventory of pointer-comparison fold sites in this checkout
  (~55 sites / ~70 call sites) and their conversion is
  `work/review/fold-sites.md`; the mapping to the rules above is one-to-one
  (same-root arithmetic, `Overlap` + in-bounds, `distinct`, foreign,
  cross-class), and all of them are *pure* (no emitter, no inserted
  instruction).
- There is no per-pass discipline to remember and no state to preserve, so the
  instrumented `-verify-frame-folds` is a test aid, not a correctness
  mechanism.
