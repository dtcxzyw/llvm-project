# 03 — Well-Formedness and Verifier Rules

AGS makes the machine's assumptions syntactic where that is possible and
cheap. This document lists the verifier rules, their cost, the rules that are
deliberately *not* verifier rules (dynamic UB or pass obligations), and why each
obligation is safe.

## 3.1 Verifier rules

### V1 — group tokens

- `llvm.frame.group()` must be in the entry block; it takes no operands.
- Its result may be used only as the `group` operand of an object declaration
  (`alloca`, `llvm.structured.alloca`, `parallel_alloca` in the same function).
  Any other use (`icmp`, `ptrtoint`, `load`, `store`, `gep`, call argument, …)
  is rejected.
- A group token cannot escape the function (structural: it is a token-like
  value, not a pointer in the alloca address space).

*Cost*: O(1) per instruction.

### V2 — objects

- An object with a `group` operand must be a **static** alloca: entry block,
  constant element count, not `inalloca`/`swifterror`. (`alloca` with a group in
  a non-entry block or with a variable size is rejected; such allocas stay
  dynamic and are out of the model.)
- `distinct` may appear only on a static object with a constant non-zero size.
- `llvm.structured.alloca` and `parallel_alloca` may carry groups/distinct; their
  physical layout is opaque, so only base-address facts are derived from them
  (interior offsets stay target-dependent, as their LangRef text says).

*Cost*: O(1).

### V3 — ranges

- `llvm.frame.range(ptr %o [, i64 off, i64 size])`: `%o` is an object
  declaration or `poison` (so DCE of an object does not leave invalid IR);
  `off`/`size` are constants with `off+size ≤ sizeof(%o)` for sized objects
  (opaque objects use `structured.gep` for interior access and whole-object
  ranges).
- `llvm.frame.end(ptr %r)`: `%r` is directly the result of a `frame.range` in
  the same function, or `poison`. No phi, select, bitcast, GEP or freeze. A pass
  that cannot preserve this must clone or drop the range; it must never
  re-point the operand (this is the `#167733`/`#151785` class made impossible).
- Each range site has exactly one opener; a range value's uses may be `end`s,
  address computations, accesses, or calls.

*Cost*: O(1) per instruction (def-use inspection, no walking of the object's
uses).

### V4 — one live range per byte of an object

Two clauses, checked with the same machinery:

1. **No re-entry of a site.** For every range site `r`: in the CFG obtained by
   removing the blocks that execute an `end` of `r`, no block that executes
   `opener(r)` may be reachable from itself. Equivalently: a second activation
   of the site cannot begin while a previous one is live.
2. **No overlapping live ranges of one object.** For every pair of distinct
   sites `r1 ≠ r2` of the same object whose extents overlap (two whole-object
   ranges always do), the sites must be sequenced: no execution may reach
   `opener(r2)` while `r1` is live, and symmetrically. Byte-disjoint sub-extent
   ranges of one object may be simultaneously live.

*Detection*: the property is **exact reachability**, which makes the check
syntactic and cheap; no alias analysis, dominance or approximation is involved.
For one object `o`, run a single forward **may-live bit-vector dataflow** over
the CFG (including `invoke` unwind edges), one bit per range site of `o`,
instruction by instruction: `opener(r)` sets bit `r`, `end(r)` clears it, the
join is union, and the block-exit state propagates to successors. The fixed
point marks bit `r` at a point iff some path reaches that point from
`opener(r)` without executing an `end` of `r` — exactly "the instance may be
live here". At every `opener(r)`, the pre-state must not contain any site whose
extent byte-overlaps `r`; clause 1 is the special case `r` itself. That is the
whole check. Cost: `O((I+E)·k_o/64)` per object (`k_o` = its number of range
sites, 1–3 in practice). The same question asked pairwise across *different*
objects is `MayCollide`; its per-pair form is a 4-state product reachability
from `opener(r1)` to `opener(r2)` avoiding the ends of `r1` (and symmetrically),
and the cheap sound form is the same may-live union intersected at blocks.
*Repair if violated*: if two sites' live periods overlap, merge them into a
single range (delete the later opener, rewrite its uses to the surviving range
value, delete the surviving range's `end`s inside the merged period); or, as the
total fallback, drop all ranges of the object and rewrite all uses to the object
value (the implicit whole-function range). Both are widening (sound) and
well-formed; the first preserves more precision. Merely deleting an `end` is
*not* a repair when it would leave two overlapping live ranges of the object.

**Not a rule**: nested ranges of *different objects*, loops, `goto` into a
scope, missing `end`s, `end`s on paths that never opened — all accepted (the
semantics is total over them). Only same-site re-entry and byte-overlapping
simultaneous ranges of one object are rejected.

### V5 — objects, groups and ranges are well-scoped

- `frame.range`/`frame.end` and the group tokens are per-function; a callee
  cannot end a caller's range (it can only use pointers, as R-CALL).
- `distinct` and groups are attached to the object declaration; there is no
  instruction to change or clear them except the monotone operations of
  `frame-commit` (which are refinements).

*Cost*: O(1).

### V6 — layout certificate (checked on demand, not in the always-on verifier)

The physical layout is a pass's output, not IR text, so there is no always-on
verifier rule for it. Instead a **layout certificate** is recomputed and checked
by a debug pass (`-verify-frame-layout`) after the layout and in
`-verify-each`-style bots:

1. Recompute `MayCollide` from the *final* IR and check (M1): no two objects
   with `MayCollide` share bytes in the emitted frame.
2. Check (M2): objects in different non-⊥ groups, and `distinct` objects, do not
   share bytes.
3. Check (M4): alignments hold.
4. Read the frame size.

*Cost*: the same `MayCollide` computation the layout already does; the check is
a comparison, not an analysis. `MayCollide` may use the cheap over-approximation
(sound for the check) and the exact pairwise product check on demand.

## 3.2 What is a verifier error vs. dynamic UB

| Situation | Reaction |
| --- | --- |
| malformed group/range operand (V1/V3) | verifier error |
| grouped/dynamic or `distinct` on zero-size object (V2) | verifier error |
| same-site range re-entry, or byte-overlapping simultaneous ranges of one object (V4) | verifier error |
| access through a dead/stale range | dynamic poison/UB (deliberately not a verifier error: this keeps load speculation, code motion and the `#157852` poison rule legal) |
| store outside every live range | dynamic UB |
| co-locating a `MayCollide` pair | layout bug, caught by V6's certificate; never representable in IR text |
| folding on an uncommitted object | pass bug, caught by the fold helper's contract (folds read `G(o1) ≠ G(o2)`/`distinct` only) and by `-verify-frame-folds` (§3.5) |

The design keeps the verifier's always-on part local (V1–V5) because the
alternative — checking that every access stays inside some live range — requires
alias analysis and would reject IR that is currently legal and that passes
produce (rnk's "legal IR regime" argument, `04` C7). What must be local and
enforced is the *lifetime structure itself* (range shapes, no re-entry), and
that is what V1–V5 check.

## 3.3 Pass obligations

Each obligation below is either *pessimization-only* (violating it costs
optimization, not correctness) or is re-checked by an analysis before the effect
is observable. There is no obligation of the form "a fold must remember to add a
fact".

### 3.3.1 Range shrinking (2.6.3)

A shrinking transformation must prove: (i) no access in the removed part;
(ii) every separation implied by the removed overlap is preserved (normally
already committed; otherwise split the group — a refinement). Violation of (i)
turns defined accesses into poison/UB; violation of (ii) can only make a
formerly-forced comparison placement-dependent, which is caught by the model's
consistency (all observations read the placement) *unless* a fold consumed the
forced value — which cannot happen because folds read committed facts, and (ii)
preserves them. In short: a wrong shrink is a bug that produces UB or loses a
fold, never a contradiction.

*Checker*: `-verify-range-conservation` (debug) computes, before/after a pass,
the set of `CoLocatable`/`MayCollide` pairs for surviving objects and reports
pairs that were forcibly separated and are no longer; run in bots over the
test-suite.

### 3.3.2 Splitting and merging objects (2.6.4, 2.6.5)

Independent splits and RAUW merges of objects require the object to be
address-unobserved. The *only* subtlety is a fold that erased the last
observation; AGS removes the subtlety by not folding same-object different-offset
comparisons in the middle end (2.6.4), so the observation is still in the IR
when the splitting/merging pass looks. Violating the rule can change forced
inequalities into placement-dependent ones; the `-verify-frame-folds` checker
(§3.5) catches folded constants whose justifying separation no longer exists.

**Observedness is a rewrite precondition, never a semantic property.** Nothing
in the machine, the groups or the fold rules asks whether an address is
observed: adding a use cannot change a program's meaning, and no fold is
justified by observedness (`04` C1). It appears only when a transformation
changes *which address facts exist* (an independent split, a merge, a
cross-frame group merge): such a rewrite is behaviour-preserving exactly when
no surviving use can observe the difference, so the pass checks that condition
in the current IR, at the moment of the rewrite. There is no future peeking: if
the condition does not hold, the pass uses the always-available fallback
(sub-extent split, keep the object). This is the same kind of precondition
`isAllocaPromotable`, `PointerMayBeCaptured` and `captures(address)` already
express today.

### 3.3.3 Inlining (2.6.7)

The inliner may merge a callee group into a caller group only if all objects in
both are address-unobserved. Violation would let a comparison of a
formerly-cross-frame pair become possibly-equal (a new behaviour). The check is
local to the inliner (it knows the groups it maps and can query
`PointerMayBeCaptured`/`captures(address)`); the effect is re-checked by
`-verify-frame-folds` (a folded constant about a cross-frame pair), and by the
model's consistency otherwise. The obligation is pessimization-only: when in
doubt, use a fresh group.

### 3.3.4 `frame-commit` monotonicity (2.6.6)

The commit may only add groups/splits/distinct. Merging two existing groups or
moving an object into a *different* existing group must not be done. The commit
API can enforce this structurally (no merge entry point); a debug pipeline
checker `-verify-frame-groups` snapshots the partition before/after each pass and
reports coarsenings (the `-debugify` pattern).

### 3.3.5 Same-base folds (2.6.4)

The middle end does not fold same-object, different-constant-offset equality
comparisons (they depend on the object not being split later). `p == p`,
`gep(o,0) == o` and offset arithmetic on the same SSA value are folded. Late
passes (after all splitting) may fold the rest; the machine evaluates them
regardless.

### 3.3.6 Object creation after the commit (2.6.8)

New objects are uncommitted; passes that want folds on them run `frame-commit`
again. This is an optimization obligation, not a correctness one.

### 3.3.7 Maintaining V4 across transformations

`frame.range`/`frame.end` are *state* operations (an opener allocates a fresh
instance, an end kills one). They are not speculatable, not CSE-able, not
hoistable out of loops, and not sinkable across accesses — the treatment today's
`lifetime` markers get, but with a defined repair. Passes that clone, move or
delete them have these rules:

- **Cloning a range site** (unrolling, versioning, tail/block duplication)
  creates a new site; if the clone's live region can overlap another range of
  the same object with byte-overlapping extents, the pass must first merge the
  periods into one range, or drop the object's ranges.
- **Hoisting an opener** (to a dominator or out of a loop) widens liveness, but
  the per-iteration `end`s inside the extended region would then kill the single
  instance on the first pass; the pass must delete those `end`s as well (merge
  the periods) for the change to be a widening at all.
- **Moving an end later / deleting an end**: a widening, but if the widened
  region overlaps another range of the same object, merge the two periods into
  one range.
- **Moving an end earlier / an opener later**: a shrink that needs the no-access
  proof (2.6.3); without it, decline.
- **Total fallback** (always available, never touches address facts): delete all
  `frame.range`/`frame.end` of the object and rewrite all uses to the object
  value. The object then has its implicit whole-function range: sound
  (widening), well-formed (no explicit ranges), costing only reuse.

The verifier enforces the result: a pass that produces overlapping live ranges
of one object or a re-entered site is rejected with a local diagnostic — it can
never be silently accepted, which is the difference from today's movable
markers. No address fact (group, `distinct`, fold) is affected by any of these
repairs.

### 3.3.8 Pointer motion and substitution

`frame.range`/`frame.end` do not restrict the motion of *address computations*;
they restrict *accesses*. The rules for passes:

- **`getelementptr` of the object value** is pure address arithmetic and may be
  hoisted, sunk, CSE'd, duplicated and dead-code eliminated freely across
  openers, ends and calls. It carries the object's (address-only) provenance.
- **`getelementptr` of a range value** carries the range's token. It cannot
  move above its operand (SSA dominance); it may move within the live range and
  may move past the range's `end` — the address value stays defined, but any
  access through it is then poison/UB. It must not be CSE'd with the result of a
  *different* range value (different instances have different tokens, exactly
  like two `malloc` results), while CSE within one range value is ordinary.
- **Accesses**: a load may be hoisted above an opener or an `end` (it becomes
  poison in the dead region); a store may not leave a live range (UB) and must
  query liveness. `frame.range`/`frame.end` are clobbers of the extent for
  GVN/MDA (state ops).
- **Substitution**: replacing a range-derived pointer that feeds an access with
  an object-derived pointer is never allowed (it turns defined accesses into
  poison/UB). The reverse substitution (object-derived → live range value) is a
  refinement, but no pass has a reason to perform it.

This is the answer to the `#230810` objection that "moving a GEP across
lifetime markers violates SSA": in AGS address computation lives on the object
value and is fully movable; only *access validity* requires a live range value,
so no address has to be re-derived when a range opens or closes.

## 3.4 Producibility

Every rule has a total fallback, so producers can always satisfy the verifier:

| Rule | Fallback |
| --- | --- |
| V1 groups | omit the group (uncommitted); `frame-commit` assigns one |
| V2 static objects | keep the alloca dynamic (out of the model; no folds) |
| V3 range shapes | use the object's implicit whole-function range |
| V4 one live range per byte | merge the object's periods into one range, or drop all of its ranges (implicit whole-function range); both widen and stay well-formed |
| V5 scoping | per-function structure is automatic |
| V6 layout | a fresh extent is always legal; the layout never fails |

Frontends that cannot compute precise ranges emit a whole-function range (the
same behavior as today's marker-free allocas: never merged, no folds). This is
what makes the upgrade path a quality migration rather than a flag day.

## 3.5 Debug and CI checkers

| Checker | What it does | Where it runs |
| --- | --- | --- |
| `-verify-frame-layout` | recomputes M1/M2/M4 for the emitted layout | layout bots, `-verify-each` |
| `-verify-range-conservation` | per pass: surviving pairs that lost a forced separation | CI over the corpus |
| `-verify-frame-groups` | per pass: no group coarsening | CI over the corpus |
| `-verify-frame-folds` | module scan: a folded equality constant whose justifying separation (`distinct`/different groups) is absent in the final IR | CI, lit tests |

These four checkers replace the current situation, where the invariants are
comments in `InstructionSimplify.cpp` and `StackColoring.cpp` and are enforced
by nothing.

## 3.6 Complexity summary

| Analysis | Cost |
| --- | --- |
| V1/V2/V3/V5 | O(1) per instruction |
| V4 | O(V+E) per range site (cut at ends) |
| `MayLive` (may dataflow) | O((V+E)·R/64) words |
| `MayCollide` exact | O(V+E) per byte-overlapping range-site pair; budgeted |
| `MayCollide` cheap | one dataflow (same as `MayLive`) |
| commit colouring | one `MayCollide` + greedy |
| layout | interval packing over the separation relation |
| V6 certificate | recompute `MayCollide` + compare |

The verifier performs no use-walking of objects to find lifetimes; range ends
are direct operands (V3). The only def-use walk anywhere is the bounded
def-chain inspection used by optional escape/capture queries (frontends and the
inliner).
