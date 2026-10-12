# 02 — Operational Semantics

The abstract machine of ESC. Section 2.1 is the configuration, 2.2 the static
relations, 2.3 the step rules, 2.4 UB/poison, 2.5 placement validity, 2.6 the
transformation contract, 2.7 constraint creation, 2.8 worked traces.

## 2.1 Configuration

```
⟨ K, μ, ξ, π, τ ⟩
```

- **K** — call stack of **activations**; an activation is
  `α = ⟨ f, Π, λ, ρ, ιn ⟩`:
  - `Π : Object(f) → [lo, hi)` — the **placement**, chosen once at entry;
  - `λ : RangeSite(f) → InstanceToken?` — the live instance of each range site;
  - `ρ` — SSA environment; `ιn` — program point.
- **μ** — memory: `(activation, object, byte-offset) → undef | byte`; heap and
  globals follow the shared model.
- **ξ** — the exposure map for `ptrtoint`/`inttoptr`: addresses → sets of
  admitting range-instance tokens, with a snapshot generation (as in `llubi`).
- **π** — current thread. `τ` — nothing else: the placement is the only address
  state, and the constraint set is static (part of the program).

Values are the shared model's; pointers carry `⟨inv, o, ι?, off⟩`: the owning
activation, the object, the range instance token (absent for address-only
pointers), and the accumulated GEP offset. `addr = Π(o).lo + off`.

## 2.2 Static relations

### 2.2.1 `Live(r)`

For a range site `r`, `Live(r)` is the set of points reachable from the opener
without executing an `end` of the instance (function exit cuts). Computed by a
forward may-dataflow over the CFG (including unwind edges); used by the verifier
(no re-entry) and by the layout.

### 2.2.2 `MayOverlap(o1, o2)`

> `MayOverlap(o1,o2)` holds iff some execution has a live range of `o1` and a
> live range of `o2` simultaneously (whole-object ranges, so "byte-overlapping"
> is automatic).

Exact check: for each pair of range sites `(r1 of o1, r2 of o2)`, ask whether
`opener(r2)` is reachable from `opener(r1)` avoiding all ends of `r1` (or
symmetrically); 4-state product reachability, `O(V+E)` per pair. A cheap sound
over-approximation is block-granularity may-live set intersection; the layout
and the certificate may use it (it can only add constraints).

### 2.2.3 Constraints

`Constr = { (o1,o2) : the function contains `frame.separate(a,b)` with a derived
from o1 and b derived from o2 }`, plus the implicit pairs created by `distinct`
(`distinct(o)` = o separated from every other object). Constraints are part of
the program text; no step changes them.

## 2.3 Step rules

### R-ENTRY

Push an activation; choose `Π` nondeterministically among all placements
satisfying M1–M4 (2.5). Bind each object to `Ptr(⟨f,o,⊥,0⟩, Π(o).lo)`; memory
starts `undef`. This is the only address nondeterminism, chosen once.

### R-ALLOCA

`%o = alloca … [, distinct]`: objects are allocated at entry; executing the
instruction binds `%o` to the object value. (Dynamic allocas are R-DYNALLOCA.)

### R-RANGE

`%r = call ptr @llvm.frame.range(ptr %o)`:

1. if `λ(site) ≠ ⊥` → **UB** (re-entry; V4 rejects statically);
2. fresh token `ι`; `λ(site) := ι`;
3. reset `μ` on the object's bytes to `undef` (the kill point for DSE);
4. bind `%r` to `Ptr(⟨f,o,ι,0⟩, Π(o).lo)`.

Each execution creates a fresh token, so loop iterations get distinct
provenance.

### R-END

`call void @llvm.frame.end(ptr %r)` with `%r = Ptr(⟨f,o,ι,0⟩,_)`:

- if `λ(site(r)) = ι` → `λ(site(r)) := ⊥`;
- otherwise (already ended, or poison) → no-op.

### R-SEPARATE

`call void @llvm.frame.separate(ptr %a, ptr %b)`: no dynamic effect. The
placement chosen at R-ENTRY already satisfies M2.

### R-LOAD / R-STORE

`%p = Ptr(⟨inv,o,ι?,off⟩, a)`; extents are the whole object (0 ≤ off < size):

- `ι ≠ ⊥`: admitted iff `λ(site(ι)) = ι`;
- `ι = ⊥` and `o` has no range sites: the implicit whole-function range is
  live; admitted;
- `ι = ⊥` and `o` has range sites: **not admitted** (address-only pointer);
- wildcard (`inttoptr`): resolved against `ξ` (some recorded token must be live).

Admitted → load returns the bytes (unwritten: `undef`); store writes.
Not admitted → **load: poison; store/atomic: UB**. Out-of-object accesses are
the shared model's rules.

### R-GEP

Adds the offset to `addr`, keeping the provenance chain; no liveness consulted;
`inbounds` poison semantics unchanged.

### R-PTRTOINT / R-PTRTOADDR

`ptrtoint` yields `addr` and records in `ξ`: the instance token for a
range-provenance pointer; the instances live at the exposure for an
address-only pointer. `ptrtoaddr` yields the same integer and records nothing.

### R-INTTOPTR

`Ptr(wildcard(snapshot), i)`; an access is admitted iff some exposed token at
that address is live at the access. An integer exposed while the object was dead
grants no access to a later range.

### R-ICMP

Compares `addr` values as integers (`ptrtoaddr` semantics). Nothing else is
consulted.

### R-COPY

`memcpy`/`memmove`/`memcmp` are byte-wise loads/stores.

### R-CALL

New activation with its own `Π`; pointers passed keep `⟨inv,o,ι⟩`, so callee
accesses are admitted while the caller's instance is live.

### R-RET / R-UNWIND / R-SUSPEND / R-LONGJMP / R-DYNALLOCA

- Return/resume: all instances end; frame released; addresses of dead values
  remain defined for address computation.
- Unwind: frames pop innermost-first; landing pads in the catching activation
  keep `Π` and `λ`; cleanup code executes `frame.end`s as written; missing ends
  widen (sound).
- Coroutine suspend: `Π, λ, μ, ξ` preserved; a range across a suspend keeps its
  value and address.
- `returns_twice`: `Π` is fixed, so a second return sees the same addresses; for
  the layout, ranges opened before the call site are treated as may-live there
  (conservative).
- Dynamic allocas (non-entry, VLAs, `stacksave`/`stackrestore`): today's
  semantics, unchanged; never constrained, never folded.

## 2.4 UB, poison, defined

| Situation | Result |
| --- | --- |
| load through a live range, in extent | defined (unwritten bytes `undef`) |
| load outside any range / stale instance | **poison** |
| store/atomic outside any range / stale instance | **UB** |
| access through the object pointer of a ranged object | load poison, store UB |
| access through the implicit range of a range-free object | defined |
| `gep`/`ptrtoint`/`ptrtoaddr`/`icmp`/`select`/`bitcast` on any value | defined; the placement's address |
| `frame.end` on a dead/foreign range | no-op |
| range re-entry while live | UB (verifier-rejected first) |
| wildcard access without a live admitting exposure | UB |
| two observations of one address relation in one execution | identical (one `Π`) |

## 2.5 Placement validity

`Π` is valid iff:

- **(M1)** for every `o1 ≠ o2` with `MayOverlap(o1,o2)`, extents are disjoint;
- **(M2)** for every `(o1,o2) ∈ Constr`, and for `distinct` objects against every
  other object, extents are disjoint;
- **(M3)** the activation's frame is disjoint from globals, live heap, the
  dynamic area, and other live activations' frames;
- **(M4)** alignment; zero-size objects may be non-unique.

The machine quantifies over all valid placements; therefore a folded constant
claiming inequality is sound exactly when M1/M2 force it.

## 2.6 Behaviour, refinement, and the transformation contract

`Beh(P)` = observable behaviours over all valid placements and `undef`/
wildcard nondeterminism; `P → P'` is sound iff `Beh(P') ⊆ Beh(P)`.

### 2.6.1 Folds

**Read-only** (usable by analysis and simplification): replace an equality
comparison with a constant iff one of:

1. `p == q` (same value / same constant offset): `true`;
2. `(o1,o2) ∈ Constr` or `distinct(o1)`/`distinct(o2)`: `false`, with the
   existing in-bounds offset/size side conditions (`computePointerICmp`);
3. cross-storage-class (object vs global / live heap / dynamic alloca /
   `byval`/`dereferenceable` argument storage): `false`;
4. either operand `null`: existing rules.

**Mutating** (only passes that may modify IR): if `MayOverlap(o1,o2)` — i.e.,
the placement is already forced to separate them (M1) — the pass **inserts
`call void @llvm.frame.separate(ptr p, ptr q)` and then folds** by rule 2. This
is the only way a commitment is created, and it is created exactly when the
optimization is performed.

Everything else is not folded: same-object different offsets are handled by rule
5 below; `MayOverlap = false` pairs are left to the machine (they may or may not
co-locate, consistently); wildcards and dynamic allocas are never folded.

5. **Same-object different constant offsets**: because `o` is one contiguous
   extent, the addresses differ. The mutating fold inserts
   `frame.separate(p,q)` (which also records that `o`'s internal offset relation
   is observed, so independent splits are blocked, 2.6.4).

**A fold never removes, weakens or re-points a constraint.** This is why
`#131927` and `#169361` are impossible: the justification is an instruction.

### 2.6.2 Extend a range

Opening earlier, ending later, deleting an end: always sound. Accesses become
more defined; M1 can only grow (the layout separates new overlaps). No
constraint changes. No state beyond the range edit.

### 2.6.3 Shrink a range

Opening later / ending earlier is sound iff the removed part contains no access
to the object (no load/store/memintrinsic through its provenance on any path).
No conservation bookkeeping is needed: any fold that consumed an overlap between
the object and another one is already protected by its own `frame.separate`
constraint (2.6.1); observations that were not folded read the placement and
stay consistent by construction.

### 2.6.4 Split and merge objects

- **Sub-extent access** does not exist: ranges cover whole objects. Smaller
  lifetimes are expressed by separate objects (frontend or SROA).
- **Independent split** (replace `%o` by new objects) and **identity merge**
  (RAUW one object into another) change which addresses exist, so they are
  allowed only when no surviving use can observe the difference: the object must
  be **address-unobserved** — no `icmp`/`ptrtoint`/`ptrtoaddr` of a derived
  pointer, no address-capturing call, no escaping store, and no
  `frame.separate` operand. Constraints count as observations: this is what
  keeps same-object offset folds stable (2.6.1 rule 5).
- When an unobserved object is split, the pieces are new objects (no
  constraints, no ranges inherited; the pass creates ranges for them if
  needed). When an unobserved object is merged into another, the survivor keeps
  its flags and constraints.

### 2.6.5 Constraint monotonicity

Constraints may be added (by folds, by the inliner, by frontends). A constraint
may be removed only when the pass proves that no surviving use can observe the
pair's relation (e.g., both objects are deleted, or the constraint is implied by
`distinct`). In practice constraints are permanent; the residual cost is one
unreclaimed slot per folded comparison whose value later dies (`08` §8.2).

### 2.6.6 Inlining

The inliner must preserve the source's forced inequalities. Before inlining, an
object of the callee and an object/value of the caller are in different live
frames, so their addresses differ (M3) even if one is dead. After inlining both
are in one frame, so:

- objects/ranges/constraints of the callee are cloned (constraints clone with
  their operands);
- for every comparison in the merged function that relates a cloned object's
  address to a caller object/value, and for every pair of *address-observed*
  cloned/caller objects (capture-based conservative case), the inliner inserts
  `frame.separate`, unless M1 already covers the pair (ranges overlap);
- ranges live at a return get an `end` on each exit path; if an end cannot be
  inserted (critical edges, `musttail`), the range stays live (a widening).

*Why:* the source program's cross-frame inequality is a behaviour; without the
constraint the layout could co-locate the pair and a comparison could change
from `false` to `true`. The constraint is pessimistic only for observed,
disjoint-range pairs; `captures(address)` refines "observed". Cross-call reuse
of unobserved objects is unaffected.

### 2.6.7 Late-created objects

Objects created after some folds (by inlining, unrolling, heap-to-stack, SROA)
behave like any object: they participate in the layout; comparisons involving
them fold by 2.6.1 (inserting constraints) whenever they may overlap. There is
no commit pass to re-run and no state to refresh.

## 2.7 Constraint creation, in one place

| Creator | When |
| --- | --- |
| a mutating fold | `MayOverlap` pair compared (rule 2.6.1 mutating), or same-object offsets |
| the inliner | cross-frame comparisons/captures (2.6.6) |
| a frontend | language guarantees the compiler cannot infer (rare; `distinct` covers the common case) |

Nothing else creates constraints, and no pass ever needs to "refresh" them.

## 2.8 Worked traces

### 2.8.1 `#45725` (disjoint ranges)

`MayOverlap(%ps,%qs)` is false, so no mutating fold adds a constraint; the
direct comparison and `@compare` both read the placement. Consistent. If the
frontend wants `false`, it adds the constraint; then both observe `false`.

### 2.8.2 `#132085` (overlapping ranges)

`MayOverlap` is true → M1 forces separation; a mutating fold of `icmp eq` adds
`frame.separate(%a,%b)` and folds. The clobbering store is impossible because
the two objects can never share bytes while overlapping.

### 2.8.3 `#169361` (fold + dead overlap)

```llvm
%1 = icmp ne ptr %a, %b
call void @llvm.assume(i1 %1)
br i1 %1, label %bb2, label %bb1
bb1:  ; start(%a); start(%b); end(%b); end(%a)  -- the only overlap
```

The fold inserts `frame.separate(%a,%b)`; deleting `bb1` later cannot remove the
constraint, so the constant stays correct. Without the constraint the fold would
be invalidated exactly as today.

### 2.8.4 `#131927` (empty range pair deletion)

A pass deleting a range pair removes range structure only; constraints are
unaffected, and `MayOverlap` is recomputed by the layout on the final ranges.
If a comparison folds later, it writes its own constraint. Nothing that was
folded can be invalidated.

### 2.8.5 The inlined self-assignment

Both ranges overlap at the comparison → mutating fold adds
`frame.separate(%this,%s)` and folds to `false`; the layout separates them; any
out-of-line copy observes `false`. The measured fold is preserved with an
explicit justification.
