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

> `MayOverlap(o1,o2)` holds iff some point has both objects may-live.

*Definition (one analysis, used everywhere).* Run the instruction-level forward
may-live bit dataflow of 2.2.1 (including unwind edges) with one bit per range
site; an object with no explicit range has the implicit whole-function range and
its bit is set at every point. Then

```
MayOverlap(o1,o2)  iff  some point has a may-live site of o1 and of o2.
```

The dataflow is a may-analysis: a set bit means "some path reaches this point
with the instance live". Two set bits at one point therefore mean "each object
can be live here", which is a *conservative* reading of "simultaneously live"
(two different paths may have set the two bits). That conservatism is deliberate
and is the definition the model uses: M1 separates every pair whose bits meet,
folds (F6) write a constraint for every pair whose bits meet, and the inliner
skips a constraint only when the same relation says the pair is separated. One
linear-time analysis, no per-pair products, no budgets.

For the **same object** (V4/V4b) the verifier instead uses the exact per-object
subset automaton over its sites (1–3 sites), because well-formedness must not
reject a legal program. `Live(r)` (2.2.1) is the same dataflow's per-site bit.

**Consequence for marker-free objects.** An object with no explicit range has
its bit set at every point, so it `MayOverlap`s every other object that has a
live range: it is separated from everything, never shares storage, and a
comparison against it never folds (F7/F9). This is the semantic default a
frontend may ignore (`01` §1.1), but stack reuse for such objects then comes
only from the upgrade's synthesis for the address-unobserved ones (`07` §7.2
step 8) or from a frontend that emits ranges. Measured cost of doing neither:
+0.54 % object-frame bytes on a 646-function corpus (`05` §5.7).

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

Constraints are **function-scope declarations, not runtime assertions**, and
their scope is the entry block: V1 requires every `frame.separate` to be an
entry-block instruction (`03` §3.1). R-ENTRY (2.3) reads the function's
constraint set and chooses `Π` among the placements satisfying M2; the
instruction's own step is the vacuous shadow of that entry-time effect. The
binding is therefore unconditional over the activation, and that is deliberate,
not an oversight:

- after a fold the folded value is an ordinary constant that later passes may
  rematerialize or move to any dominated position; "the constraint dominates
  every use of the erased comparison" is not a property any later pass could
  preserve or check. An assume-like, position-dependent reading would need
  exactly that bookkeeping — the fragile "remember where the fact came from"
  machinery this model exists to eliminate (`#169361`);
- because entry always executes, "the constraint binds" and "the constraint is
  declared for the whole activation" are the same statement: there is no path
  on which the declaration is conditionally active;
- the price is bounded and accepted: a pair compared only on a never-taken path
  is still separated (at most one pair per fold). Measured in `05` §5.7.

The instruction is the carrier because it is the only LLVM construct that
(a) is an operand use of both objects (keeps them alive, blocks split/merge),
(b) survives DCE, and (c) is verifier-checkable. The canonicalizer hoists
stragglers from other producers into the entry block (recreating operand GEPs
there) and deduplicates by resolved pair; it never sinks, and never removes the
last constraint for a pair.

### 2.2.4 Object resolution

Every static rule that talks about "the object a pointer comes from" uses one
syntactic function, defined here and nowhere else:

```
resolve(p) -> { (o, off), ... } | unknown
  p is an object declaration (alloca / structured.alloca / parallel_alloca
    lane)                                  -> { (o, 0) }
  p is the result of frame.range(o)        -> { (o, 0) }
  p is a bitcast of p' (same AS) or a llvm.ptrmask of p' with the constant
    mask -1                                -> resolve(p')
  p is a getelementptr / llvm.ptradd of p' with a constant offset k
                                           -> { (o, off+k) | (o,off) ∈ resolve(p') }
  p is a phi/select whose every incoming operand resolves
                                           -> the union of the incoming (o,off)
  otherwise                                -> unknown
```

It walks SSA def-use chains through casts, constant GEPs, `ptradd`, identity
`ptrmask` and phi/select only, never through memory or calls, so it is O(chain)
and local.

**Resolution vs. finding the uses of an object.** `resolve` answers "which
object, at which offset" *for the static rules* (constraints, folds, layout,
the memory-effect anchors of `06` §6.3.1) and deliberately returns `unknown`
for anything it cannot name exactly. The transformation preconditions ("no
access in the removed part", "address-unobserved", shrink/split/merge/inline
rewrites) need a different question — "which instructions can use a pointer of
object `o`" — and use the **use closure**:

```
uses(o) = every instruction with an operand in the closure, where the closure
  starts at {o} and follows *any* derived value: every GEP form (including
  variable indices), casts, select/phi, freeze, ptrtoint/inttoptr/ptrtoaddr,
  stores of a closure value, and returns;
  a call with a closure argument is a *capturing use*; a pointer loaded from
  memory or computed by an opaque call is an *unknown use*.
```

An object with an unknown use is treated as observed by every precondition
(conservative). A rewrite pass that must find accesses to rewrite (upgrade,
inliner, split) uses the same closure: it either rewrites all discovered
accesses or falls back to the implicit range (upgrade/inliner) / declines
(split). Being conservative is always sound here because it only ever *fails*
the precondition; `resolve` being exact is what keeps the created facts
(§2.2.3) checkable in O(1).

*Unique resolution* means the set has exactly one element. The rules that need
an object identity (verifier V1/V3, constraint operands, the layout, the
constraint-canonicalization pass) require **unique** resolution. Folds may use
non-unique resolution if **every** resolved pair agrees: the per-arm rule of
`04` §4.1/F12 — an arm is a pair of resolved elements, one from each side, and
the fold happens only when all arms give the same answer (inserting one
constraint or offset observation per arm that needs one). A fold that would
need two different answers does not happen. `unknown` resolution (a load, a
call, `inttoptr`, a masked `ptrmask`, an unresolved arm of a phi/select) makes a
pointer "foreign" for the fold rules (F9) — it is still a perfectly valid
access handle at run time.

`poison` is not a resolution: an operand that is `poison` makes the consuming
comparison `poison` (shared model) and is not folded.

The resolution deliberately does not include `ptrmask` (unless the mask is
`-1`), `inttoptr`, loads, calls or `freeze`; a pass that wants to fold through
such a chain must first materialize the pointer with an equivalent shape, or
decline. This is what keeps the verifier and the folds free of alias analysis.

## 2.3 Step rules

### R-ENTRY

Push an activation. Let `D` be the function's **constraint set**, read
statically from its entry block: for every `frame.separate` in function `f`,
the resolved base-object pair (or offset observation, which adds nothing to
`D`), plus the pairs induced by `distinct`. Choose `Π` nondeterministically
among the placements satisfying M1–M4 (2.5), with M2 instantiated at `D`. Bind
each object to `Ptr(⟨f,o,·,0⟩, Π(o).lo)`; memory starts `undef`. This is the
only address nondeterminism, chosen once; the entry-block constraint
instructions are consumed here.

### R-ALLOCA

`%o = alloca … [, distinct]`: objects are allocated at entry; executing the
instruction binds `%o` to the object value. (Dynamic allocas are R-DYNALLOCA.)

### R-RANGE

`%r = call ptr @llvm.frame.range(ptr %o)`:

1. if `%o` is `poison`: the result is `poison`; no token is created and no
   bytes are reset;
2. if `λ(site) ≠ none`, or if another range site of the **same object** has a live
   instance → **UB** (a range site cannot be re-entered, and one object cannot
   have two concurrent live ranges; V4/V4b reject both statically);
3. fresh token `ι`; `λ(site) := ι`;
4. reset `μ` on the object's bytes to `undef` (the kill point for DSE);
5. bind `%r` to `Ptr(⟨f,o,ι,0⟩, Π(o).lo)`.

Each execution creates a fresh token, so loop iterations get distinct
provenance.

### R-END

`call void @llvm.frame.end(ptr %r)` with `%r = Ptr(⟨f,o,ι,0⟩,_)`:

- if `λ(site(r)) = ι` → `λ(site(r)) := none`;
- otherwise (already ended, or poison) → no-op.

### R-SEPARATE

`call void @llvm.frame.separate(ptr %a, ptr %b)`: no dynamic effect. The
declaration was read by R-ENTRY, which chose `Π` from the placements satisfying
M2; executing the instruction changes nothing.

### R-LOAD / R-STORE

`%p = Ptr(⟨inv,o,ι?,off⟩, a)`; extents are the whole object (0 ≤ off < size):

- `ι ≠ none`: admitted iff the owning activation's λ (the λ of `inv`) maps
  `site(ι)` to `ι`. `%p` may be a phi/select of several instances of the same
  site (ops get a path-specific token) or of instances of different sites of
  one object as long as V4b holds at run time;
- `ι = none` and `o` has no range sites: the implicit whole-function range is
  live; admitted;
- `ι = none` and `o` has range sites: **not admitted** (address-only pointer);
- wildcard (`inttoptr`): resolved against `ξ` (some recorded token must be live
  in its owning activation).

Admitted → load returns the bytes (unwritten: `undef`); store writes.
Not admitted → **load: poison; store/atomic: UB**. Out-of-object accesses are
the shared model's rules. Atomics use the same admission test; the address does
not change, so no new atomicity rule is needed.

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
consulted. In particular two pointers of **one object** compare by their
constant offsets whatever their instance states are: a stale range value and a
fresh one of the same object at the same offset compare `eq` (`true`), and
`inttoptr(ptrtoint(old))` still cannot *access* the new bytes — freshness is an
access property, not an address property. Two instances at different offsets of
one object compare `ne` (one contiguous extent).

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
  the layout and the fold relations this is handled conservatively and totally:
  in a function that contains a `returns_twice` call site, every range opened
  before the call is treated as may-live across it, and **no two objects of the
  function may be merged** (every pair counts as may-overlapping for that
  activation). V4 is checked on the normal CFG: a program whose *opener site*
  can be re-executed by a second return is UB (re-entry, R-RANGE) — well-formed
  setjmp code opens its ranges after the call or re-opens per iteration. Rare,
  defined, and cheap.
- Dynamic allocas (non-entry, VLAs, `stacksave`/`stackrestore`): today's
  semantics, unchanged; out of the object model (no ranges, no `distinct`, no
  constraints). A comparison of a frame object with a dynamic allocation of
  the same activation is the permanent cross-class fact of `04` §4.1 item 5
  (the static frame and the dynamic area are region-disjoint); everything else
  about them follows the shared model.

### 2.3.1 The remaining value and instruction forms

Everything not listed as a step rule is either a value form of the shared model
or out of scope; the assignment below is complete for the middle end:

| Form | ESC rule |
| --- | --- |
| `freeze` | a pointer that was not `poison` passes through with its `⟨inv,o,ι,off⟩`; `freeze` of a `poison` pointer yields some fixed pointer value (shared model), and so does `freeze` of a `poison` range value. Does not admit or kill an instance. |
| `select`/`phi` of pointers | ordinary SSA: each incoming value keeps its own `⟨inv,o,ι,off⟩`; a use resolves the instance on its path. Access validity is per-path; `frame.end`'s operand is restricted to the direct `frame.range` result (V3), so no ambiguity arises there. |
| `bitcast` (same AS) | identity on `⟨inv,o,ι,off⟩`. |
| `addrspacecast` | out of the stack model: the result is a foreign (unresolvable) pointer; accesses use the shared model's non-integral/AS rules. |
| `ptrtoint`/`ptrtoaddr`/`inttoptr`/`ptrmask` | shared model; `ξ` rules of R-PTRTOINT/R-INTTOPTR; `ptrmask` with a mask other than `-1` loses resolution (the result is foreign). |
| `atomicrmw`/`cmpxchg`/atomic load/store | accesses with the same admission test as R-LOAD/R-STORE; atomicity and ordering are the shared model's. |
| vector of pointers (`<N x ptr>`) | supported as values; `icmp` of vectors is compared lane-wise on `addr`; object-to-object *folds* are not performed for vector comparisons (no constraint form per lane), so a vector comparison of distinct objects stays unfolded. |
| `memcpy`/`memmove`/`memset`/`memcmp`/`bcmp` | byte-wise accesses (R-COPY); pointers must resolve (or be foreign as the shared model allows). |
| `llvm.assume` | an ordinary use; `assume(false)` is UB as in the shared model. It may keep a comparison observable, which is exactly why folds write constraints. |
| coroutine intrinsics (`coro.suspend`, `coro.begin`, …) | R-SUSPEND; the activation state (`Π, λ, μ, ξ`) is preserved. |
| `va_arg`/`vastart`/`vaend` | shared model, out of the stack model. |
| `indirectbr`/`callbr` | CFG forms; they add successors to the may-live dataflow exactly like `br` (all listed targets). |
| `gc.statepoint`/GC intrinsics, `inalloca`, `swifterror`, MSVC EH | out of scope, shared model as today. |
| inline asm | an opaque call for our purposes: it is an access-capturing use, never folded across. |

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
| `frame.range(poison)` | the result is `poison`; nothing is opened, no bytes reset |
| `undef` operand of `range`/`end`/`separate` | treated exactly as `poison` (result poison / no-op / no-op); the shared model's `undef` rules are not consulted for the stack facts |
| comparing two pointers of one object | constant offsets decide; instance state is irrelevant |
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
   Foreign storage (`byval`/`sret`/plain arguments) is deliberately excluded
   even though the source relation is genuinely true: a constraint cannot name
   a foreign pointer (V1 requires object-derived operands), so the fold would
   have no justification that survives inlining. The *relation* is still
   enforced — different live activations are disjoint (M3), and after inlining
   the byval storage is live across the whole inlined region, so M1 separates
   it from every live callee object (`02` §2.6.6) — only the constant is
   deferred to the point where both sides are objects of one function
   (F3/F6);
4. either operand `null`: existing rules.

**Mutating** (only passes that may modify IR): if `MayOverlap(o1,o2)` — i.e.,
the placement is already forced to separate them (M1) — the pass **inserts
`call void @llvm.frame.separate(ptr p, ptr q)` and then folds** by rule 2. This
is the only way a commitment is created, and it is created exactly when the
optimization is performed.

Everything else is not folded: same-object different offsets are handled by rule
5 below; `MayOverlap = false` pairs are left to the machine (they may or may not
co-locate, consistently); wildcards are never folded, and dynamic allocas only
by the permanent region-disjointness fact of rule 3 (frame vs the activation's
dynamic area).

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

Opening later / ending earlier is a weakening and is allowed only when **both**
hold:

1. the removed part contains no access to the object (no load/store/memintrinsic
   through its provenance on any path);
2. the object is **address-unobserved**: no surviving `icmp`/`ptrtoint`/
   `ptrtoaddr` of a derived pointer, no address-capturing call (any call use is
   conservative), no escaping store of the pointer, and no `frame.separate`
   operand.

Condition 2 is where the language's "live objects are distinct" guarantee
lives: removing an overlap of an observed object would turn a forced-false
observation into a placement-dependent one (Ralf's monotonicity rule). Folds are
already protected by their own constraints (2.6.1), but *unfolded* observations
are exactly what this condition protects. There is no "materialize instead"
variant: ranges are the frontend's prescription, and an observed object keeps
them. `-verify-frame-shrink` re-checks the condition in debug builds.

### 2.6.4 Split and merge objects

- Ranges cover whole objects; smaller lifetimes are expressed by separate
  objects (frontend or SROA). One object has at most one live range at a time
  (V4b).
- **Independent split** (replace `%o` by new objects): allowed only when `%o`
  is **address-unobserved** (the use closure of `02` §2.2.4: no
  `icmp`/`ptrtoint`/`ptrtoaddr` of a derived pointer, no address-capturing
  call, no escaping store, no `frame.separate` operand, no unknown use). The
  pieces are **entry-block objects** (V2) cloned from `%o` — a pass that cannot
  place them there (or cannot rewrite every access of the original, found via
  the use closure) declines. A constraint counts as an observation; this is
  what keeps same-object offset folds stable (2.6.1 rule 5).
- **Identity merge** (RAUW one object into another): allowed only when **both**
  objects are address-unobserved (`uses` empty of observations) **and**
  `¬MayOverlap(o1,o2)` **and** the two objects have the same constant size.
  The second condition concerns accesses, not addresses: merging two objects
  that may be simultaneously live would put two live ranges on one storage,
  change what loads observe, and violate V4b. Accesses of the merged-away
  object are rewritten to the survivor at the same (constant) offsets; the
  survivor keeps its own `distinct` and gets `distinct` if the merged-away
  object had it. Because both objects are unobserved, neither is a
  `frame.separate` operand, so no constraint needs rewriting; if either is,
  the merge is forbidden.
- **Deleting an object**: an object that is an operand of a `frame.separate` is
  never unused (the constraint is a use), so it cannot be deleted; the
  constraint and the object stay. An object with **no uses at all** — no
  accesses, no ranges (their results are uses), no constraints, no address
  uses — is deleted together with its ranges. Deleting a `frame.range`/
  `frame.end` pair whose range value is otherwise unused is a **shrink** and
  must satisfy 2.6.3 (it can only remove a may-live site of an
  address-unobserved object); the `removeTriviallyEmptyRange` port (`06`
  §6.3.1) applies this condition.

**Why the preconditions are sound.** Splits and merges *create* objects, and
the target machine quantifies over more placements of those objects than the
source had. The precondition "no surviving observation" removes the only
channel through which the extra freedom could be seen: with no `icmp`/
`ptrtoint`/`ptrtoaddr`/capture/constraint, no surviving instruction can compare
the pieces' addresses, and byte accesses see the same bytes through the pieces'
ranges as through the original's. A later pass cannot reintroduce an observation
"out of nothing": the only way a new comparison of existing pointers appears is
by decomposition of an existing comparison (`icmp (select c,a,b), x` becomes
`c ? icmp a,x : icmp b,x`), and the existing comparison is itself an observation
that blocked the split; the inliner's constraint insertion (2.6.6) is the only
other writer of address facts and fires only for address-observed pairs. This is
the same argument as shrink condition 2 (2.6.3), and it is why both
preconditions mention `frame.separate` operands explicitly.

### 2.6.5 Constraints are permanent

Constraints may be added (by folds, by the inliner, by frontends) and are never
removed while their objects exist. They are operand uses, so they also keep
their objects alive for deletion/split/merge purposes; deleting an object that
is an operand of a constraint is impossible while the constraint exists. The
bound is one constraint per folded comparison; no tracking, no cleanup, no
reclamation rule.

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
  `frame.separate` in the entry block — **unless `MayOverlap` (2.2.2) already
  separates the pair**, because that is exactly the relation the layout
  enforces;
- when the inliner materializes a range for a cloned object that had none, it
  must rewrite that object's accesses to the new range value. Materializing
  such a range is the intended default (it is what gives the layout cross-call
  reuse and removes the "marker-less always live" cost of `02` §2.2.2);
  leaving the implicit whole-function range is the sound fallback when the
  access rewrite cannot be done;
- when the inliner materializes `byval` storage (or an `sret` return slot)
  as a caller object, it gives that object a range covering the inlined call
  region (or leaves the implicit range). This is what keeps the source's
  `&byval_arg != &callee_local` relation: in the source it is M3 (different
  live activations); after inlining the byval storage is live for the whole
  inlined region and the callee locals live inside it, so the pair is
  `MayOverlap` and M1 enforces the same inequality structurally;
- ranges live at a return get an `end` on each exit path; if an end cannot be
  inserted (critical edges, `musttail`), the range stays live (a widening);
- **comparisons the inliner cannot justify are not inlinable**: if a callee
  comparison relates a cloned object to a pointer that does not resolve
  (2.2.4) to an object of the caller or callee (a raw `inttoptr`, a foreign
  pointer), no constraint can be written (V1). The inliner then declines the
  inline of that callee rather than silently dropping a source inequality.
  The enumeration is by construction only over the callee's comparisons and
  compared/captured pairs, never over all object pairs.

Insertion details:

- constraints are inserted in the entry block of the merged function and are
  **rehosted, not spliced**: a cloned callee constraint does not travel with
  the inlined body, it is re-created (or deduplicated) at the caller's entry,
  where R-ENTRY reads it;
- `MayOverlap` is computed **before** the insertion; adding a constraint does
  not change `MayOverlap` (it depends on ranges only), so no analysis
  invalidation is needed and the inliner never has to re-query;
- cloned constraints keep their operands' *unique* resolution (2.2.4) after
  substitution; a constraint whose operand would become a `phi` of different
  objects must be rewritten to the resolved base object (with an entry GEP if
  offsets matter) or the transformation declined. Duplicate constraints (same
  resolved pair) are deduplicated;
- the inliner never merges two objects into one while a constraint names either
  of them; a merge that would leave a constraint unsatisfiable declines.

*Why:* the source program's cross-frame inequality is a behaviour; without the
constraint the layout could co-locate the pair and a comparison could change
from `false` to `true`. The constraint is pessimistic only for observed,
disjoint-range pairs; `captures(address)` refines "observed". Cross-call reuse
of unobserved objects is unaffected. The insertion cost is bounded by the
number of compared/captured pairs at the call site; `captures(address)` narrows the
set.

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
  CoroSplit must preserve it. An object whose address lives across a suspend
  moves into the coroutine frame and **leaves the stack model**: its storage is
  now a coroutine-frame (heap-like) allocation, so V2/V3 no longer apply to it;
  it keeps a stable address, is disjoint from the resumed stack frame (M3) and
  from every other live coroutine-frame allocation (allocation disjointness),
  so the relations the source's constraints expressed hold structurally. Its
  range ops are rebuilt only where the opener and the accesses land in the same
  split function; otherwise they are dropped (the object is heap-like and the
  object value is the handle) and the source inequalities remain guaranteed by
  the allocation-disjointness fact (`05` §5.6).
- **Sanitizers / SafeStack replacing an alloca's storage**
  (`__asan_stack_malloc` etc.): the pass may redirect the *physical* storage,
  but the model object stays the alloca (it keeps its address identity,
  ranges and constraints; ASan's fake stack is a placement detail outside the
  model), or the pass declines and keeps the alloca. A pass may not silently
  drop a constraint, and a replacement storage may not be introduced as a new
  model object (V2).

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
