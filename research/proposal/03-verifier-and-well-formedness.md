# 03 — Well-Formedness and Verifier Rules

## 3.1 Verifier rules

### V1 — constraints

- `llvm.frame.separate(ptr %a, ptr %b)`: both operands are derived, through
  constant GEPs/bitcasts, from object declarations of this function **or from
  `frame.range` values of such objects**, or are `poison`. The **base objects**
  are what the constraint talks about.
- Different base objects: the pair joins `Constr`; M2 separates their extents.
- Same base object: the operands must have different constant offsets; the
  instruction is then an *offset observation* (2.2.3) that imposes nothing on
  the placement. Identical offsets (or the same value) are rejected as
  unsatisfiable.
- `poison` operands: no effect (so DCE of an object does not leave invalid IR).
  A fold that cannot name both objects must not fold.
- The result is `void`. The intrinsic has side effects so generic DCE keeps it,
  but it has no runtime effect and no positional semantics; a dedicated
  constraint-canonicalization pass may hoist it to the entry block, sink,
  duplicate or deduplicate it (dedup by operand pair). Constraints are
  function-local.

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

- `llvm.frame.range(ptr %o)`: `%o` is an object declaration (`alloca`, or the
  result of `llvm.structured.alloca`/`parallel_alloca`) or `poison`; the result
  is a fresh pointer value.
- `llvm.frame.end(ptr %r)`: `%r` is directly the result of a `frame.range` in
  the same function, or `poison`. No phi, select, bitcast, GEP or freeze; a pass
  that cannot keep this clones or drops the range instead of re-pointing it
  (the `#167733`/`#151785` class).
- A range value may be used by `end`s, address computations, accesses and calls.

*Cost*: O(1); no walking of the object's uses.

### V4 — one live range per object

Two clauses, both evaluated with the per-object may-live dataflow of `02`
§2.2.2 (instruction-level, including unwind edges; implicit ranges count as
live everywhere):

1. **no site re-entry**: for every range site `r`, `r` is not may-live at its
   own opener (a re-entry would create a second instance);
2. **no concurrent ranges of one object**: at no point are two sites of the
   same object both may-live.

*Detection*: per object, the **subset automaton** over its range sites
(instruction-level states = the set of sites whose instance is live), which is
exact and small (an object has 1–3 sites); the block-granularity may-live
dataflow is the conservative pre-filter.
*Repair*: a site that can be re-entered or overlapped must be widened into a
single range (delete its duplicate openers and the intervening ends, or fall
back to the implicit whole-function range). Merely dropping an `end` is not a
repair: it can create the concurrency this rule forbids.

*Not a rule*: nested ranges of *different* objects, loops, `goto` into scopes,
missing ends, ends on paths that never opened — all accepted.

### V5 — scoping

Ranges, constraints and `distinct` are per-function; a callee cannot end a
caller's range (it can only use passed pointers).

### V6 — layout certificate (on demand)

The physical layout is a pass output, not IR text. `-verify-frame-layout`
recomputes from the *final* IR:

1. M1: no two objects with `MayOverlap` share bytes;
2. M2: every object pair in `Constr` (and every `distinct` object against all
   others) is disjoint; same-object offset observations impose nothing;
3. M4: alignment; then reports the frame size.

The certificate recomputes `MayOverlap` **with the definition of `02` §2.2.2** —
the same relation the layout used; a different relation would either fail to
check the guarantee or reject a legal layout.

## 3.2 Verifier error vs dynamic UB

| Situation | Reaction |
| --- | --- |
| malformed constraint/range operand (V1/V3) | verifier error |
| `distinct` on a dynamic/zero-size object (V2) | verifier error |
| range re-entry or concurrent ranges of one object (V4) | verifier error |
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
transform; a same-object offset fold inserts an offset observation. This is the
core discipline, local to the folding helper: read-only queries never create
constraints. A violation would leave a constant whose justification can later
disappear — the `#169361` mechanism. It is enforced by tests per fold site and
by the instrumented `-verify-frame-folds` (§3.5).

### 3.3.2 Range shrinking (2.6.3)

Shrinking requires the no-access proof **and** condition 2 of 2.6.3: the object
is address-unobserved, or every separation the removed overlap implied for a
surviving observation is materialized as `frame.separate`. Folds are already
protected by their own constraints; *unfolded* observations are what the second
condition protects. Violating the first turns defined accesses into poison/UB;
violating the second can turn a forced-false observation into a
placement-dependent one. Both are checked by the instrumented
`-verify-frame-shrink`.

### 3.3.3 Splitting and merging objects (2.6.4)

Independent splits require the object to be address-unobserved; identity merges
require both objects unobserved **and** `¬MayOverlap`. "Observed" includes being
an operand of `frame.separate`, which closes the fold-erasure loophole (a folded
comparison is gone from the IR, but its constraint remains as the observation).
The `¬MayOverlap` condition is about accesses: merging two simultaneously-live
objects would put two live ranges on one storage and violate V4b.

### 3.3.4 Constraint removal (2.6.5)

A constraint may be removed only with a proof that no surviving use can observe
the pair's relation. In practice constraints are permanent; the instrumented
`-verify-frame-folds` reports a folded pair whose covering constraint is gone.

### 3.3.5 Inlining (2.6.6)

The inliner inserts constraints for cross-frame comparisons and address-observed
cloned/caller pairs, skipping one only when `MayOverlap` (the layout's relation)
already separates the pair; it rewrites accesses when it materializes a range for a
cloned object; and it widens when it cannot insert an `end`. The check is local;
the fallback (insert a constraint, keep the implicit range, widen) is always
available. Violating it can change a forced-false cross-frame comparison into a
possibly-equal one.

### 3.3.6 What "observed" means everywhere

Observedness is **never a semantic property**: the machine, the placement rules
and the fold rules do not consult it. It is only a *rewrite precondition*
(2.6.3/2.6.4) or a precision knob (2.6.6): a transformation that changes which
addresses exist must show that no surviving use can see the difference, checked
in the current IR at the moment of the rewrite. If the check fails, the pass
declines or uses a fallback. This is the same kind of precondition as
`isAllocaPromotable` / `PointerMayBeCaptured` / `captures(address)`.

### 3.3.7 Pointer motion, substitution, and access handles

Ranges restrict *accesses*, never *address computation*:

- **`getelementptr` of an object value** is pure address arithmetic and may be
  hoisted, sunk, CSE'd, duplicated and DCE'd freely across openers, ends and
  calls. It carries the object's address-only provenance.
- **`getelementptr` of a range value** carries the range token. It cannot move
  above its operand (SSA); it may move within the live range and past the
  range's `end` (the address stays defined, but an access through it is then
  poison/UB). It must not be CSE'd with the result of a *different* range value
  (different instances = different tokens, like two `malloc`s); CSE within one
  range value is ordinary.
- **Accesses**: a load may be hoisted above an opener or an `end` (poison in the
  dead region); a store may not leave a live range (UB). `frame.range` is a
  write of the object's bytes and `frame.end` a terminator/clobber, exactly as
  `06` §6.3 states for MemorySSA.
- **Substitution**: replacing a range-derived pointer that feeds an access with
  an object-derived pointer is never allowed (defined accesses would become
  poison/UB). The reverse substitution is a refinement but no pass needs it.
- **Materializing a range** for an object that had none (inliner, upgrade) must
  rewrite that object's accesses to the new range value; if that cannot be done,
  keep the implicit range (`02` §2.6.6, `07` §7.2).

This is the answer to the `#230810` objection that "moving a GEP across lifetime
markers violates SSA": address computation lives on the object value and is
fully movable; only access validity needs a live range value, so no address has
to be re-derived when a range opens or closes.

## 3.4 Producibility

| Rule | Fallback |
| --- | --- |
| V1 constraints | omit them (no commitment; maximal reuse) |
| V2 objects | keep the alloca dynamic (out of the model) |
| V3 ranges | use the object's implicit whole-function range |
| V4 one live range per object | merge the object's sites into one range, or fall back to the implicit whole-function range |
| V6 layout | a fresh extent is always legal; the layout never fails |

Frontends that cannot compute precise ranges emit the implicit whole-function
range: correct, never merged, no folds.

## 3.5 Debug and CI checkers

Three obligations cannot be checked after the fact (a fold erases its operands;
a shrink is local), so those checkers are **instrumented**: the pass records its
decision and the checker validates it.

| Checker | What it does |
| --- | --- |
| `-verify-frame-layout` | recomputes M1/M2/M4 for the emitted layout with the layout's own `MayOverlap` (V6) |
| `-verify-frame-folds` | instruments the fold helper: records `(o1,o2)` before each fold and checks at the end that each pair is covered by a constraint, `distinct`, a permanent cross-class fact, or same-object offsets. A post-hoc scan of constants is impossible (their operands are gone) |
| `-verify-frame-shrink` | instruments range shrinking: snapshots surviving address observations before the edit and checks condition 2 of 2.6.3 after it |
| `-verify-frame-inline` | instruments the inliner: records cloned-object/caller pairs and checks each against M1 (`MayOverlap`) or an inserted constraint |

## 3.6 Complexity

| Analysis | Cost |
| --- | --- |
| V1/V2/V3/V5 | O(1) per instruction |
| V4 | per-object subset automaton over its sites (exact, 1–3 sites); may-live dataflow as pre-filter |
| `Live` may-dataflow | O((V+E)·R/64) words |
| `MayOverlap` exact | O(V+E) per range-site pair; cheap form is one dataflow |
| layout | interval/graph packing over M1 ∪ constraints |
| V6 certificate | recompute `MayOverlap` + compare |

No use-walking of objects to find lifetimes; constraints and ends are direct
operands.
