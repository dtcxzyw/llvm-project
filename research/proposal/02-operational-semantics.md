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

> `MayOverlap(o1,o2)` holds iff some execution reaches a point where both
> objects have a live range at the same time (whole-object ranges, so byte
> overlap is automatic; an object with no explicit range has the implicit
> whole-function range and is live at every point).

*Exact computation.* Take the product of the two per-object "live" automata
over the **instruction-level** CFG (including unwind edges), with states
`{}`, `{r1}`, `{r2}`, `{r1,r2}`; `MayOverlap` holds iff the `{r1,r2}` state is
reachable. For two explicit sites there is an equivalent formulation: the state
is reachable iff `opener(r2)` is reachable from `opener(r1)` without executing
an `end` of `r1` (both are live immediately after the opener), or symmetrically;
this must be evaluated instruction by instruction, because an `end` and an
opener can sit in the same block in either order. Implicit ranges are "live
everywhere" and simply participate as permanently set bits.

*Approximation.* A cheap sound over-approximation is the block-granularity
may-live bit dataflow (the same one V4 uses): a bit set at a block boundary
means "may be live here", and a block where both bits may be set is a candidate.
The layout, the inliner and the certificate **must agree on the approximation
used** (2.6.6): a constraint may be skipped in favour of M1 only if the
separation the layout will actually enforce is at least as strong.

### 2.2.3 Constraints

Two kinds of `frame.separate` instructions:

- **Object pair constraints**: `a` and `b` derive from *different* objects.
  `Constr` collects those pairs; M2 requires their extents to be disjoint. The
  implicit pairs created by `distinct` (`distinct(o)` = o separated from every
  other object) join the same set.
- **Offset observations**: `a` and `b` derive from the *same* object with
  different constant offsets. The inequality follows from the object being one
  contiguous extent, so the instruction imposes no additional placement
  requirement; its only role is to be an operand use that keeps the object
  address-observed for the split/merge precondition (2.6.4) — this is how a
  same-object offset fold records itself.

Constraints are part of the program text; no step changes them.

## 2.3 Step rules

### R-ENTRY

Push an activation; choose `Π` nondeterministically among all placements
satisfying M1–M4 (2.5). Bind each object to `Ptr(⟨f,o,·,0⟩, Π(o).lo)`; memory
starts `undef`. This is the only address nondeterminism, chosen once.

### R-ALLOCA

`%o = alloca … [, distinct]`: objects are allocated at entry; executing the
instruction binds `%o` to the object value. (Dynamic allocas are R-DYNALLOCA.)

### R-RANGE

`%r = call ptr @llvm.frame.range(ptr %o)`:

1. if `λ(site) ≠ none`, or if another range site of the **same object** has a live
   instance → **UB** (a range site cannot be re-entered, and one object cannot
   have two concurrent live ranges; V4/V4b reject both statically);
2. fresh token `ι`; `λ(site) := ι`;
3. reset `μ` on the object's bytes to `undef` (the kill point for DSE);
4. bind `%r` to `Ptr(⟨f,o,ι,0⟩, Π(o).lo)`.

Each execution creates a fresh token, so loop iterations get distinct
provenance.

### R-END

`call void @llvm.frame.end(ptr %r)` with `%r = Ptr(⟨f,o,ι,0⟩,_)`:

- if `λ(site(r)) = ι` → `λ(site(r)) := none`;
- otherwise (already ended, or poison) → no-op.

### R-SEPARATE

`call void @llvm.frame.separate(ptr %a, ptr %b)`: no dynamic effect. The
placement chosen at R-ENTRY already satisfies M2.

### R-LOAD / R-STORE

`%p = Ptr(⟨inv,o,ι?,off⟩, a)`; extents are the whole object (0 ≤ off < size):

- `ι ≠ none`: admitted iff `λ(site(ι)) = ι`;
- `ι = none` and `o` has no range sites: the implicit whole-function range is
  live; admitted;
- `ι = none` and `o` has range sites: **not admitted** (address-only pointer);
- wildcard (`inttoptr`): resolved against `ξ` (some recorded token must be live).

Admitted → load returns the bytes (unwritten: `undef`); store writes.
Not admitted → **load: poison; store/atomic: UB**. Out-of-object accesses are
the shared model's rules.

### R-GEP

Adds the offset to `addr`, keeping the provenance chain; no liveness consulted;
`inbounds` poison semantics unchanged.

### R-PTRTOINT / R-PTRTOADDR

`ptrtoint` yields `addr` and records in `ξ`:

- for a range-provenance pointer: its instance token;
- for an address-only pointer of an object **with** explicit ranges: the
  instances live at the exposure (possibly none);
- for an address-only pointer of a **range-free** object: the object's implicit
  range marker, so `inttoptr(ptrtoint(&x))` round-trips and accesses while the
  object is live (the C14 heap-equivalence requirement).

`ptrtoaddr` yields the same integer and records nothing.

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
- `returns_twice` / `longjmp`: the second return may resume any state reachable
  at the first entry to the call. `Π` is fixed, so addresses do not change and a
  `longjmp` does not execute intervening `end`s. The machine's rule: an instance
  live at the call site stays live across the call; an instance whose opener may
  have executed before the call may also be live after the second return. For
  the layout this is handled conservatively and totally: in a function that
  contains a `returns_twice` call site, every range opened before the call is
  treated as may-live across it, and **no two objects of the function may be
  merged** (every pair counts as may-overlapping for that activation). V4/V4b
  are checked under the same assumption. Rare, defined, and cheap.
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
| range re-entry, or a range of the same object opened while another is live | UB (V4/V4b reject first) |
| wildcard access without a live admitting exposure | UB |
| two observations of one address relation in one execution | identical (one `Π`) |

## 2.5 Placement validity

`Π` is valid iff:

- **(M1)** for every `o1 ≠ o2` with `MayOverlap(o1,o2)`, extents are disjoint;
- **(M2)** for every object pair `(o1,o2) ∈ Constr` with `o1 ≠ o2`, and for
  `distinct` objects against every other object, extents are disjoint (offset
  observations between two pointers of one object need nothing: the object is
  one extent);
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
3. cross-storage-class against a **permanent** class (globals, live heap
   allocations with allocation-disjointness, dynamic allocas): `false`.
   Argument storage (`byval`, `dereferenceable`) is deliberately excluded: a
   later inlining turns it into a frame object, the justification would vanish
   with no trace, and no constraint can name a foreign pointer. After inlining
   the same comparison is an object-vs-object case and folds by rule 2 with its
   own constraint;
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
   `frame.separate(p,q)` — an *offset observation* (2.2.3): it imposes nothing on
   the placement and only records that `o`'s internal offset relation is
   observed, so independent splits are blocked (2.6.4).

**A fold never removes, weakens or re-points a constraint.** This is why
`#131927` and `#169361` are impossible: the justification is an instruction.

### 2.6.2 Extend a range

Opening earlier, ending later, deleting an end: always sound. Accesses become
more defined; M1 can only grow (the layout separates new overlaps). No
constraint changes. No state beyond the range edit.

### 2.6.3 Shrink a range

Opening later / ending earlier is a weakening and needs **both**:

1. the removed part contains no access to the object (no load/store/memintrinsic
   through its provenance on any path);
2. the separation the removed overlap implied for surviving observations is
   preserved: either the object is **address-unobserved** (no surviving
   `icmp`/`ptrtoint`/`ptrtoaddr`, no address-capturing call, no escaping store,
   no `frame.separate` operand), or the pass materializes `frame.separate` for
   every surviving observation that connected the object with an object it may
   have overlapped in the removed part.

Folds that consumed an overlap already wrote their own constraint (2.6.1), so
they are never invalidated by a shrink; *unfolded* observations are exactly what
condition 2 protects. The default is to decline when the object is observed;
`-verify-frame-shrink` re-checks the condition in debug builds.

### 2.6.4 Split and merge objects

- Ranges cover whole objects; smaller lifetimes are expressed by separate
  objects (frontend or SROA). One object has at most one live range at a time
  (V4b).
- **Independent split** (replace `%o` by new objects): allowed only when `%o`
  is **address-unobserved** — no `icmp`/`ptrtoint`/`ptrtoaddr` of a derived
  pointer, no address-capturing call, no escaping store, and no
  `frame.separate` operand. The pieces are new objects with fresh ranges; every
  access of the original must be rewritten to a piece's range (or the pass
  keeps the object). A constraint counts as an observation; this is what keeps
  same-object offset folds stable (2.6.1 rule 5).
- **Identity merge** (RAUW one object into another): allowed only when **both**
  objects are address-unobserved **and** `¬MayOverlap(o1,o2)`. The second
  condition concerns accesses, not addresses: merging two objects that may be
  simultaneously live would put two live ranges on one storage, change what
  loads observe, and violate V4b. The survivor keeps its `distinct` and
  constraints; the merged-away object's constraints are rewritten (or are
  vacuous if the survivor already satisfies them).
- **Deleting an object** whose value is unused deletes its ranges and
  constraints with it (a constraint whose folded value is still live prevents
  the deletion).

### 2.6.5 Constraint monotonicity

Constraints may be added (by folds, by the inliner, by frontends). A constraint
may be removed only when the pass proves that no surviving use can observe the
pair's relation (e.g., both objects are deleted, or the constraint is implied by
`distinct`). In practice constraints are permanent; the residual cost is one
unreclaimed slot per folded comparison whose value later dies (`08` §8.2).

### 2.6.6 Inlining

The inliner must preserve the source's forced inequalities. Before inlining, an
object of the callee and an object/value of the caller are in different live
frames, so their addresses differ (M3) even if one of them is dead. After
inlining both are in one frame, so:

- objects, ranges and constraints of the callee are cloned (constraints clone
  with their operands; duplicates per pair are deduplicated);
- for every comparison in the merged function that relates a cloned object's
  address to a caller object/value, and for every pair of address-observed
  cloned/caller objects (the conservative capture case), the inliner inserts
  `frame.separate` in the entry block — **unless the separation is already
  enforced by M1 under the same `MayOverlap` approximation the layout uses**
  (2.2.2). Skipping a constraint because a *precise* relation finds no overlap
  while the layout uses a *cheaper* relation would be unsound; the two must
  share the approximation;
- when the inliner materializes a range for a cloned object that had none, it
  must rewrite that object's accesses to the new range value (or leave the
  implicit whole-function range); otherwise defined accesses become poison/UB;
- ranges live at a return get an `end` on each exit path; if an end cannot be
  inserted (critical edges, `musttail`), the range stays live (a widening).

*Why:* the source program's cross-frame inequality is a behaviour; without the
constraint the layout could co-locate the pair and a comparison could change
from `false` to `true`. The constraint is pessimistic only for observed,
disjoint-range pairs; `captures(address)` refines "observed". Cross-call reuse
of unobserved objects is unaffected. The insertion cost is bounded by the
number of compared/captured pairs at the call site (precision is an open
problem, `08`).

### 2.6.7 Other transformations that change address facts

- **Late-created objects** (inlining, unrolling, SROA pieces): they behave like
  any object; comparisons involving them fold by 2.6.1 (inserting their own
  constraints) whenever they may overlap. No commit pass, no refresh.
- **Storage-class changes** (heap-to-stack, `byval` materialization, stack
  promotion): a fold may have used the *permanent* cross-class separation
  (2.6.1 rule 3). A pass that changes an object's storage class must preserve
  those claims: mark the resulting frame object `distinct` (or insert
  constraints covering every comparison the old class justified). `distinct` is
  the conservative choice; it costs reuse for converted objects only.
- **Coroutine splitting**: the semantics is defined on the unsplit activation;
  CoroSplit must preserve it — an object whose address lives across a suspend is
  materialized in the coroutine frame, its ranges and constraints move with it,
  and address stability across the suspend is guaranteed by `Π` (`05` §5.6).
- **Sanitizers / SafeStack replacing an alloca with a call**
  (`__asan_stack_malloc` etc.): the replacement storage becomes the object;
  ranges and constraints keep their operands, or the pass declines and keeps the
  alloca. A pass may not silently drop a constraint.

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
