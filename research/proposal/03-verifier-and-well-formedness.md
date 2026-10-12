# 03 — Well-Formedness and Verifier Rules

## 3.1 Verifier rules

### V1 — constraints

- `llvm.frame.separate(ptr %a, ptr %b)`: both operands are pointers derived
  (through constant GEPs/bitcasts) from object declarations of the same
  function, or `poison`; the two *objects* must differ (identical operands are
  rejected as unsatisfiable; same-object constant offsets with different values
  are trivially true and accepted).
- The result is `void`; the call is side-effecting (never DCE'd) but has no
  positional semantics: it may be hoisted, sunk, duplicated or deduplicated.
- Constraints are function-local; they cannot escape.

*Cost*: O(1) per call.

### V2 — objects and `distinct`

- Objects are static allocas (entry block, constant size, not
  `inalloca`/`swifterror`) or `structured.alloca`/`parallel_alloca`.
- `distinct` appears only on a static object with a constant non-zero size; it
  is monotone (passes may add, never clear).
- Dynamic allocas (non-entry, VLAs, `stacksave`/`stackrestore` region) are
  outside the model: they carry no ranges, no `distinct`, no constraints.

*Cost*: O(1).

### V3 — ranges

- `llvm.frame.range(ptr %o)`: `%o` is an object declaration or `poison`; the
  result is a fresh pointer value.
- `llvm.frame.end(ptr %r)`: `%r` is directly the result of a `frame.range` in
  the same function, or `poison`. No phi, select, bitcast, GEP or freeze; a pass
  that cannot keep this clones or drops the range instead of re-pointing it
  (the `#167733`/`#151785` class).
- A range value may be used by `end`s, address computations, accesses and calls.

*Cost*: O(1); no walking of the object's uses.

### V4 — no range re-entry

For every range site `r`: in the CFG obtained by removing the blocks that
execute an `end` of `r`, no block executing `opener(r)` is reachable from
itself. Detected by one reachability query per site (cut at ends); repaired by
dropping the offending `end`s (widening) or by hoisting the range.

*Not a rule*: nested ranges of different objects, loops, `goto` into scopes,
missing ends, ends on paths that never opened — all accepted.

### V5 — scoping

Ranges, constraints and `distinct` are per-function; a callee cannot end a
caller's range (it can only use passed pointers).

### V6 — layout certificate (on demand)

The physical layout is a pass output, not IR text. `-verify-frame-layout`
recomputes from the *final* IR:

1. M1: no two objects with `MayOverlap` share bytes;
2. M2: every constraint pair (and every `distinct` object against all others)
   is disjoint;
3. M4: alignment; then reports the frame size.

The recomputation may use the cheap `MayOverlap` over-approximation (sound for
the check) and the exact pairwise check on demand. Cost: the layout's own
analysis plus a comparison.

## 3.2 Verifier error vs dynamic UB

| Situation | Reaction |
| --- | --- |
| malformed constraint/range operand (V1/V3) | verifier error |
| `distinct` on a dynamic/zero-size object (V2) | verifier error |
| range re-entry (V4) | verifier error |
| access through a dead/stale range | dynamic poison/UB (keeps load speculation and `#157852` legal) |
| store outside every live range | dynamic UB |
| a layout violating M1/M2 | layout bug, caught by the V6 certificate; not representable in IR text |

The always-on part of the verifier is local (V1–V5). Checking that every access
lies inside a live range would need alias analysis and would reject IR that
passes legitimately produce; that is deliberately dynamic, exactly as
`lifetime` semantics is today.

## 3.3 Pass obligations

Every obligation is either *pessimization-only* or re-checked before its effect
is observable. None of them is of the form "remember to add a fact later".

### 3.3.1 Fold discipline (2.6.1)

A mutating fold of a `MayOverlap` pair must insert `frame.separate` in the same
transform. This is the core discipline, and it is *local* to the folding
helper: a read-only query never creates it; a mutating InstCombine-style fold
does. A violation (folding without the constraint) would leave a constant whose
justification can later disappear — the `#169361` mechanism. It is enforced by
tests per fold site plus `-verify-frame-folds` (a debug pass that re-runs the
fold decision on surviving comparisons and reports constants that would not be
justified; see §3.5).

### 3.3.2 Range shrinking (2.6.3)

Shrinking requires the no-access proof. There is no additional conservation
obligation: folds carry their own constraints, and unfolded observations read
the placement. Violating the no-access proof turns defined accesses into
poison/UB — a local, detectable error (`-verify-frame-access` in debug builds
re-checks removed regions with AA).

### 3.3.3 Splitting and merging objects (2.6.4)

Independent splits and identity merges require the object to be
address-unobserved. "Observed" includes being an operand of `frame.separate`;
this is what prevents the fold-erasure loophole (a folded comparison is gone
from the IR, but its constraint remains as the observation). Violating the rule
can change forced inequalities into placement-dependent relations, caught by
`-verify-frame-folds`.

### 3.3.4 Constraint removal (2.6.5)

A constraint may be removed only with a proof that no surviving use can observe
the pair's relation. In practice constraints are permanent; `-verify-frame-folds`
reports any constant whose covering constraint is gone.

### 3.3.5 Inlining (2.6.6)

The inliner inserts constraints for cross-frame comparisons and for
address-observed cloned/caller pairs. Violating it lets a formerly-forced
comparison become possibly-equal. The check is local (the inliner knows the
cloned objects and can query `PointerMayBeCaptured`/`captures(address)`); the
fallback (insert a constraint, or widen a range) is always available.

### 3.3.6 What "observed" means everywhere

Observedness is **never a semantic property**: the machine, the placement rules
and the fold rules do not consult it. It is only a *rewrite precondition*
(2.6.4) or an inliner precision knob (2.6.6): a transformation that changes
which addresses exist must show that no surviving use can see the difference,
checked in the current IR at the moment of the rewrite. If the check fails, the
pass declines (or uses a fallback). This is the same kind of precondition as
`isAllocaPromotable` / `PointerMayBeCaptured` / `captures(address)`.

## 3.4 Producibility

| Rule | Fallback |
| --- | --- |
| V1 constraints | omit them (no commitment; maximal reuse) |
| V2 objects | keep the alloca dynamic (out of the model) |
| V3 ranges | use the object's implicit whole-function range |
| V4 no re-entry | drop the end (widen) or hoist the range |
| V6 layout | a fresh extent is always legal; the layout never fails |

Frontends that cannot compute precise ranges emit the implicit whole-function
range: correct, never merged, no folds.

## 3.5 Debug and CI checkers

| Checker | What it does |
| --- | --- |
| `-verify-frame-layout` | recomputes M1/M2/M4 for the emitted layout (V6) |
| `-verify-frame-folds` | scans for folded equality constants whose justifying constraint/`distinct`/cross-class fact is absent, and re-checks the fold decision on surviving comparisons |
| `-verify-frame-access` | re-checks removed range regions with AA (shrink proofs) |
| `-verify-frame-inline` | re-checks the inliner's constraint insertion for merged functions |

## 3.6 Complexity

| Analysis | Cost |
| --- | --- |
| V1/V2/V3/V5 | O(1) per instruction |
| V4 | O(V+E) per range site (cut at ends) |
| `Live` may-dataflow | O((V+E)·R/64) words |
| `MayOverlap` exact | O(V+E) per range-site pair; cheap form is one dataflow |
| layout | interval/graph packing over M1 ∪ constraints |
| V6 certificate | recompute `MayOverlap` + compare |

No use-walking of objects to find lifetimes; constraints and ends are direct
operands.
