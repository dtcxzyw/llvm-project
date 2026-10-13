# 03 — Well-Formedness and Verifier Rules

## 3.1 Verifier rules

### V1 — constraints

- `frame.separate` is an **entry-block declaration**: the instruction must be
  in the function's entry block (`02` §2.2.3; R-ENTRY reads it there). A
  constraint in any other block is a verifier error, with the defined repair
  "hoist it to the entry block" (the canonicalizer below does exactly that).
- Both operands have **unique resolution** (2.2.4) to object declarations of
  this function through the allowed cast/GEP chain, or are `poison`. Because
  the instruction is in the entry block, its operands must also be available
  there: object declarations, entry-block constant GEPs/ptradd of them, or
  `poison`. A `frame.range` result is *not* accepted (the opener may be
  defined later); the fact is about the base objects, and the emitter
  recreates the entry GEPs it needs. The resolved pairs `(o1,off1)`, `(o2,off2)`
  are what the constraint talks about.
- Different base objects: the pair joins `Constr`; M2 separates their extents.
- Same base object: the offsets must differ; the instruction is then an *offset
  observation* (2.2.3) that imposes nothing on the placement. Identical offsets
  (or the same value) are rejected as unsatisfiable.
- Both offsets are constant; a `phi`/`select` operand (non-unique resolution),
  a dynamic GEP, an `inttoptr`/load result, or any other foreign pointer is
  rejected. This is deliberate: constraints must be decidable in O(1) and
  function-local. A pass that cannot produce such an operand must not fold
  (2.6.1).
- The two operands must be pointers in the same address space (the model's
  object rules apply to the default stack address space; see V2).
- `poison` operands: no effect (so DCE of an object does not leave invalid IR).
  `undef` is treated as `poison` for this purpose. A fold that cannot name both
  objects must not fold.
- The result is `void`. The intrinsic has side effects (an `IntrWriteMem`
  `IntrInaccessibleMemOnly` call, `06` §6.3) so generic DCE keeps it. The
  constraint-canonicalization pass moves stragglers into the entry block
  (recreating their operand GEPs there from the objects and constants) and
  **deduplicates** constraints with the same resolved operand pair. It never
  sinks, never deletes the last constraint for a resolved pair, and never
  changes an operand's resolved pair. Constraints are function-local.

*Cost*: O(1) per call.

### V2 — objects and `distinct`

- Objects are static allocas (entry block, constant size, not
  `inalloca`/`swifterror`) or `structured.alloca`/`parallel_alloca`.
- `structured.alloca` counts as an object only when its physical size is
  statically known and non-zero; an object whose size is not statically known
  carries no ranges, no `distinct` and no constraints (V3). The byte extent of
  a `structured.alloca` is opaque to the memory-effect hooks of `06` §6.3.1
  (sound, imprecise until an explicit size story lands).
- `distinct` appears only on a static object with a constant non-zero size; it
  is monotone (passes may add, never clear).
- Dynamic allocas (non-entry, VLAs, `stacksave`/`stackrestore` region) are
  outside the model: they carry no ranges, no `distinct`, no constraints.
- The model's objects live in one address space: the alloca's address space
  (default address space 0 for the standard pipeline). `frame.separate` requires
  both operands in the same address space (V1); the layout treats each address
  space independently and never co-locates objects of different spaces.
  Address-space changes (`addrspacecast`) produce foreign pointers, not objects.
- Zero-size objects are allowed but supply no semantic facts: no `distinct`
  (V2), no ranges (V3), no constraints (V1 rejects the pair), no folds (F8).

*Cost*: O(1).

### V3 — ranges

- `llvm.frame.range(ptr %o)`: `%o` is an object declaration (`alloca`, or the
  result of `llvm.structured.alloca`/`parallel_alloca`) of the model's address
  space (V2), or `poison`; the result is a fresh pointer value. The object
  must have a constant non-zero size (a zero-size object has no bytes to
  range over).
- `llvm.frame.end(ptr %r)`: `%r` is directly the result of a `frame.range` in
  the same function, or `poison`. No phi, select, bitcast, GEP or freeze; a pass
  that cannot keep this clones or drops the range instead of re-pointing it
  (the `#167733`/`#151785` class).
- A range value may be used by `end`s, address computations, accesses and calls.
- An object may not be opened both with `frame.range` and old
  `llvm.lifetime.start/end` markers (V7).

*Cost*: O(1); no walking of the object's uses.

### V4 — one live range per object

Two clauses, both evaluated with the per-object may-live dataflow of `02`
§2.2.2 (instruction-level, including unwind edges and all `indirectbr`/`callbr`
successors; unreachable blocks are ignored, since they cannot execute):

1. **no site re-entry**: for every range site `r`, `r` is not may-live at its
   own opener (a re-entry would create a second instance);
2. **no concurrent ranges of one object**: at no point are two sites of the
   same object both may-live.

*Detection*: per object, the **subset automaton** over its range sites
(instruction-level states = the set of live sites), which is exact. Realistic
frontends produce 1–3 sites; an object with more than 8 sites is a verifier
**error** with a defined repair performed by the producer (merge the sites into
one range, or fall back to the implicit whole-function range), not an automatic
rewrite the verifier cannot do. Clause 2 is referred to as **V4b** elsewhere in
the document set.

*Repair*: a site that can be re-entered or overlapped must be widened into a
single range (delete its duplicate openers and the intervening ends, or fall
back to the implicit whole-function range). Merely dropping an `end` is not a
repair: it can create the concurrency this rule forbids.

*Not a rule*: nested ranges of *different* objects, loops, `goto` into scopes,
missing ends, ends on paths that never opened — all accepted.

### V5 — scoping

Ranges, constraints and `distinct` are per-function; a callee cannot end a
caller's range (it can only use passed pointers). A range *handle* is an
ordinary value and may cross a call, be stored, returned, or captured; only the
opener and the end are function-local, and only the owning activation's `λ`
decides validity (R-LOAD).

### V6 — layout certificate (on demand)

The physical layout is a pass output, not IR text. `-verify-frame-layout`
recomputes from the *final* IR:

1. M1: no two objects with `MayOverlap` share bytes;
2. M2: every object pair in `Constr` (and every `distinct` object against all
   others) is disjoint; same-object offset observations impose nothing;
3. M4: alignment; then reports the frame size.

The certificate recomputes `MayOverlap` **with the definition of `02` §2.2.2** —
the same relation the layout used; a different relation would either fail to
check the guarantee or reject a legal layout. M3 (frames/heap/globals) is a
frame-allocation property, not visible in one function's IR; it is checked by
inspection of the frame allocator, not by this certificate.

### V7 — no mixed modes

A function may not contain both `llvm.frame.*` and `llvm.lifetime.*`
instructions on the same object; a module is either converted (`07` §7.2) or
legacy. The verifier **rejects** a `frame.range` whose object still has
lifetime markers (the object would have two contradictory prescriptions). A
residual lifetime marker on an object with no `frame.*` instruction in an
otherwise converted module is only a **warning**: the upgrade drops it. Legacy
IR that never goes through the upgrade keeps today's marker semantics (and
today's known inconsistencies, `07` §7.1).

## 3.2 Verifier error vs dynamic UB

| Situation | Reaction |
| --- | --- |
| malformed constraint/range operand (V1/V3) | verifier error |
| `distinct` on a dynamic/zero-size object (V2) | verifier error |
| range on a zero-size object, or on an object with lifetime markers (V2/V3) | verifier error |
| range re-entry or concurrent ranges of one object (V4) | verifier error |
| mixed `frame.*` and `lifetime.*` on one object (V7) | verifier error |
| access through a dead/stale range | dynamic poison/UB (keeps load speculation and `#157852` legal) |
| store outside every live range | dynamic UB |
| access through the object value of a ranged object | dynamic poison/UB, audited by `-verify-frame-access` (§3.3.8) |
| a layout violating M1/M2 | layout bug, caught by the V6 certificate; not representable in IR text |

The always-on part of the verifier is local (V1–V7). Checking that every access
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

*Implementation.* The pointer-comparison funnel carries an optional
**constraint emitter**: an insertion point (`IRBuilder` anchor) plus a
`MayOverlap` oracle. The oracle is a function analysis that runs the may-live
bit dataflow of `02` §2.2.2 once, caches its result in the
`FunctionAnalysisManager`, and is invalidated when the CFG or any range
structure changes. Inserting a constraint does not invalidate it: `MayOverlap`
depends on ranges only, never on constraints. Read-only consumers
(`SimplifyQuery` without an emitter: plain InstSimplify, analyses, SCEV
queries) decline every fold that would need a commitment; mutating consumers
(InstCombine, the inliner, the fold sites of `04` §4.6) pass the emitter.
There is no module-level persistent cache of `MayOverlap`; each function
analysis instance is scoped to one pass run.

### 3.3.2 Range shrinking (2.6.3)

Shrinking requires the no-access proof **and** condition 2 of 2.6.3: the object
must be address-unobserved (no surviving `icmp`/`ptrtoint`/`ptrtoaddr`, no
capturing call, no escaping store, no `frame.separate` operand). There is no
"materialize the separations instead" variant: ranges are the frontend's
prescription and an observed object keeps them. Folds are already protected by
their own constraints; *unfolded* observations are what condition 2 protects.
Violating the first condition turns defined accesses into poison/UB; violating
the second can turn a forced-false observation into a placement-dependent one.
Both are checked by the instrumented `-verify-frame-shrink`.

### 3.3.3 Splitting and merging objects (2.6.4)

Independent splits require the object to be address-unobserved; identity merges
require both objects unobserved **and** `¬MayOverlap`. "Observed" includes being
an operand of `frame.separate`, which closes the fold-erasure loophole (a folded
comparison is gone from the IR, but its constraint remains as the observation).
The `¬MayOverlap` condition is about accesses: merging two simultaneously-live
objects would put two live ranges on one storage and violate V4b.

### 3.3.4 Constraint removal (2.6.5)

Constraints are **never removed** while their objects exist; there is no
"remove with a proof" case. The only transformations that touch them are the
canonicalizer's hoist and duplicate-dedup (`03` §3.1 V1), neither of which
drops the last constraint for a resolved pair. The instrumented
`-verify-frame-folds` reports a folded pair whose covering constraint is gone,
which can only be a bug.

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

### 3.3.8 Access handles: the port obligation and its audit

The strict rule of R-LOAD/R-STORE ("an access to an object with explicit ranges
must go through a range-derived handle; the object value is address-only") is
what makes freshness derivable for *all* pointers of the object, including
pointers created before any range and exposures via `ptrtoint`. It is a rule
about accesses, so it cannot be enforced by the verifier after the fact (a
pointer's provenance may flow through memory). It is therefore (a) a fixed
design rule with (b) a bounded port list and (c) a best-effort auditor.

Passes that create, move or rewrite accesses and must preserve the rule:

| Pass / mechanism | What it must do |
| --- | --- |
| `frame-upgrade` (`07` §7.2) | rewrite region accesses to the range value; fall back to the implicit range when provenance cannot be preserved |
| inliner (`02` §2.6.6) | when it materializes a range for a cloned object, rewrite that object's accesses to the handle |
| `MemCpyOpt` call-slot / `performStackMoveOptzn` | pass the range handle to the call (or create/extend a range); never re-point an existing ranged access to the object value |
| `PromoteMemToReg` / mem2reg | promotion deletes the object and all accesses; if the object has ranges, it may only promote when the result is unobservable, else it declines (today's `isAllocaPromotable` shape) |
| `SROA` / `LogicalSROA` | carry the handle through field rewrites; split only unobserved objects; the pieces get their own ranges |
| byval/sret materialization, coroutine outlining, `CodeExtractor`/`HotColdSplit` | a range handle is an ordinary value and may cross the call/outline boundary (the opener and end stay in the owning function, V5); accesses on the far side use the passed handle |
| `LoopVectorize`/`VPlan`, `LowerMatrixIntrinsics`, TRE, InstCombine rewrites | when an access's base resolves to a ranged object, keep or create the handle at a dominating position; the fallback is to widen the range, never to use the object value |

`-verify-frame-access` is a best-effort auditor, not a verifier rule: for every
load/store/atomic/memintrinsic in the function it runs `resolve` (2.2.4) on the
pointer and reports when the pointer uniquely resolves to an object **with**
explicit ranges along a path that never crosses a `frame.range` (a
range-derived handle resolves through it, `2.2.4`). Pointers whose provenance
flowed through memory or through mixed phis are not caught; those remain the
discipline of the passes above. Running the auditor over the pipeline corpus
(the `07` test plan) is what keeps the port honest.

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
| `-verify-frame-access` | best-effort audit of access handles (§3.3.8): resolves each access pointer and reports object-value accesses to ranged objects; provenance that flowed through memory is out of its reach and stays a pass discipline |

## 3.6 Complexity

| Analysis | Cost |
| --- | --- |
| V1/V2/V3/V5/V7 | O(1) per instruction; V1/V3 resolution is O(SSA chain) |
| V4 | per-object subset automaton over its sites (exact, ≤8 sites); may-live dataflow as pre-filter |
| `Live` may-dataflow | O((V+E)·R/64) words |
| `MayOverlap` (the dataflow of `02` §2.2.2) | one linear dataflow; a per-pair product reachability is diagnostics only (`05` §5.2) |
| `uses(o)` closure (preconditions, rewrites) | O(SSA chain) per object, conservative through memory |
| layout | interval/graph packing over M1 ∪ constraints |
| V6 certificate | recompute `MayOverlap` + compare |
| `-verify-frame-access` (audit) | O(chain) per access pointer; no AA |

No use-walking of objects to find lifetimes; constraints and ends are direct
operands.
