# 02 — Operational Semantics

This is the primary deliverable: a stepwise abstract machine for AGS. It is
written so that `llubi` can implement it directly (`07`). Section 2.1 gives the
configuration; 2.2 the static relations; 2.3 the step rules; 2.4 the
UB/poison table; 2.5 placement validity; 2.6 the transformation contract
(refinement rules); 2.7 the `frame-commit` pass; 2.8 worked traces.

Conventions: instructions are LLVM IR; `%x` are SSA values; `o` ranges over
objects (`alloca`/`structured.alloca`/`parallel_alloca` sites of the current
function); `r` over range sites (`llvm.frame.range` instructions); `ι` over
range *instances* (dynamic occurrences); `⊥` means "no group / uncommitted".

## 2.1 Configuration

A configuration of the machine is a tuple

```
⟨ K, μ, ξ, π, τ ⟩
```

- **K** — the call stack of **activations**. An activation is
  ```
  α = ⟨ f, Π, λ, ρ, ιn, call-site ⟩
  ```
  - `f`: the function;
  - `Π : Object(f) → [lo, hi)` — the **placement** (frame offsets), chosen once
    at entry and fixed;
  - `λ : RangeSite(f) → InstanceToken?` — the currently live instance of each
    range site (a partial map; at most one per site by rule R-RANGE);
  - `ρ` — the SSA environment (values for SSA names);
  - `ιn` — the program point.
- **μ** — memory: a map from `(activation, object, byte-offset)` to a byte
  value drawn from `{undef, byte…}`; heap/global memory is the shared model's.
- **ξ** — the **exposure map** for `ptrtoint`/`inttoptr`: a map from integer
  addresses to sets of *admitting tokens* (range-instance tokens), with a
  generation counter for wildcard snapshots (as in `llubi` today).
- **π** — the current thread; **τ** — nothing else (no other free state: the
  placement is the only address state).

Semantic values are the shared model's, with pointers carrying a **provenance
chain**:

```
v ::= poison | undef | iN | Ptr(π, addr) | ...
π ::= ⟨ inv , o , ι? , off ⟩
```

`inv` is the activation that owns the object, `o` the object, `ι` the range
instance token (absent for address-only pointers), `off` the accumulated
`getelementptr` offset. `addr(v) = Π(o).lo + off` for a frame pointer.

`blk(v)` denotes the object `o`; `tok(v)` the range instance (if any).

## 2.2 Static relations

The machine's step rules and the placement validity use two relations computed
from the function's IR.

### 2.2.1 `MayLive`

For a range site `r`, the *live region* is the set of program points reachable
from the opener's execution without executing an `end` of this instance (or the
function exit). Statically:

```
Live(r) = { p : p reachable from opener(r) in the CFG where all blocks that
                execute a frame.end(r) are cut }
```

(For a site with no `end`, the cut set is empty and `Live(r)` is everything
reachable from the opener.) The standard forward may-dataflow over the CFG
computes the same information in `O(|CFG| · |ranges| / 64)` words; `Live` is
used by the verifier (V4) and by the commit.

### 2.2.2 `MayCollide`

For objects `o1`, `o2`:

> `MayCollide(o1,o2)` holds iff there is an execution in which a range instance
> of `o1` and a range instance of `o2` are simultaneously live and their byte
> extents overlap.

Exact computation: for each pair of range sites `(r1 of o1, r2 of o2)` whose
extents overlap, ask whether the two-instances-live state is reachable in the
product of the two per-site live automata (4 states; `O(V+E)` per pair), using
the criterion already established in the dossier: `MayCollide(r1,r2)` iff
`opener(r1)` can reach `opener(r2)` avoiding all `end`s of `r1`, or symmetrically.
A sound over-approximation is the may-live set intersection at block
granularity; it is cheaper and may over-separate. The machine's validity only
needs *sound* (over-approximating) `MayCollide`; the commit wants precision for
stack size.

### 2.2.3 Co-location freedom

```
CoLocatable(o1,o2) :=
      ¬distinct(o1) ∧ ¬distinct(o2) ∧
      ( G(o1) = G(o2) = ⊥                      -- both uncommitted
        ∨ G(o1) = G(o2)                         -- same group
        ∨ G(o1) = ⊥ ∨ G(o2) = ⊥ )               -- at least one uncommitted
```

where `G(o)` is the group of `o` (⊥ if none). Equivalently: a **grouped**
object may co-locate only with objects of its own group or with uncommitted
objects; two objects with different non-⊥ groups and `distinct` objects are
never co-located. (This rule is stated so that `frame-commit` is a refinement:
assigning a group to an uncommitted object only *removes* co-locations — see
2.6.6.)

## 2.3 Step rules

We write `⟨K, μ, ξ, π, τ⟩ → ⟨K', μ', ξ', π', τ'⟩`. `⊥` marks immediate UB;
`poison` is a value that propagates per the shared model.

### R-ENTRY (call / program start)

Push a new activation for `f`. Choose a **placement** `Π` for the activation
nondeterministically among all placements satisfying (M1)–(M4) of 2.5. Bind every
object of `f` to `Ptr(⟨f,o,⊥,0⟩, Π(o).lo)`. Initialize `λ(r) = ⊥` for all range
sites. Memory starts as `undef` for every byte of every object. Record `Π`; no
later step re-chooses it. This is the model's only address nondeterminism.

### R-GROUP

`%g = call ptr @llvm.frame.group()`: binds `%g` to the token `g`. No dynamic
effect (group tokens are static, per-function). The result may be used only as
an object's group operand (V1).

### R-ALLOCA

`%o = alloca … [, group %g] [, distinct]`: objects are allocated at entry
(R-ENTRY already bound them). Executing the instruction binds `%o` to the object
value `Ptr(⟨f,o,⊥,0⟩, Π(o).lo)`. (Static objects have a single activation per
function execution; dynamic allocas are R-DYNALLOCA below.)

### R-RANGE

`%r = call ptr @llvm.frame.range(ptr %o [, i64 off, i64 size])`:

1. If `λ(site) ≠ ⊥`, or if another range of the same object is live with a
   byte-overlapping extent → **UB** (V4 rejects both cases statically in
   well-formed IR: clause 1 is a site re-entry, clause 2 is the intra-object
   analogue of M1).
2. Pick a fresh instance token `ι`; set `λ(site) := ι`.
3. Reset `μ` on `[Π(o).lo+off, Π(o).lo+off+size)` to `undef` (a fresh live range
   has uninitialized contents; this is the kill point for DSE).
4. Bind `%r` to `Ptr(⟨f, o, ι, off⟩, Π(o).lo+off)`.

Each execution creates a fresh `ι` (fresh provenance), even for repeated
executions of one site (loops).

### R-END

`call void @llvm.frame.end(ptr %r)` with `%r` bound to `Ptr(⟨f,o,ι,off⟩, a)`:

- if `λ(site(r)) = ι` → set `λ(site(r)) := ⊥` (the instance ends; addresses and
  values are unaffected);
- otherwise (already ended, or the pointer is poison) → no-op.

Ends are not reference-counted and not ordered (matching LangRef's
`lifetime.end` idempotence and the t88931 answer).

### R-LOAD

`%v = load T, ptr %p`, `%p = Ptr(⟨inv,o,ι?,off⟩, a)`:

1. **Bounds/aliasing**: `[a, a+|T|) ⊆ [Π(o).lo, Π(o).hi)` and `inv` is a live or
   suspended activation and `blk(p) = o`; otherwise the shared model's
   `based on` rules apply (UB for a foreign object without provenance).
2. **Admission**:
   - `ι ≠ ⊥`: admitted iff `λ(site(ι)) = ι` (the exact instance is live) and
     `[a,a+|T|)` lies within the range's extent (for sub-extents).
   - `ι = ⊥` and `o` has **no** range sites in the function: the object's
     **implicit whole-function range** is live; admitted for any in-bounds
     bytes.
   - `ι = ⊥` and `o` **has** explicit range sites: **not admitted** (an
     address-only object pointer cannot access a ranged object; the frontends
     and the upgrade use range values).
   - `p` has a **wildcard** provenance (`inttoptr`): resolved against `ξ` as in
     `llubi`; admitted iff some recorded token is live and covers the bytes.
3. If admitted: return the bytes (unwritten bytes are `undef`).
4. If not admitted: return **poison** (this is `#157852`'s rule, generalized to
   freshness: a stale range pointer is poison even if a later range of the same
   object is live at the same address).

### R-STORE

Identical to R-LOAD with the failure cases being **UB** instead of poison
(including: stale range, dead/absent range, wildcard without an admitting
exposure). Atomics follow R-STORE with UB on every failure. Stores never write
into another object's live bytes: M1 guarantees that simultaneously live
byte-overlapping ranges are at disjoint addresses.

### R-GEP

`getelementptr` adds the (constant or computed) offset to `addr`, keeping the
provenance chain (`inv,o,ι`), including `inbounds` poison semantics as today.
No liveness is consulted: address computation is valid before, inside, between
and after live ranges.

### R-PTRTOINT / R-PTRTOADDR

`ptrtoint p` yields `addr(p)`. Additionally:

- if `p` carries a range instance `ι` (as a token or as an implicit range), set
  `ξ[addr(p)] ∪= {ι}`;
- if `p` carries an object but no token, set `ξ[addr(p)] ∪= { ι : λ(site) = ι
  for some range site of the object }` — i.e. **only the instances live at the
  exposure** (possibly the empty set or the implicit-range marker). An address
  exposed while the object is dead therefore grants no access to any later range
  (`#230810`'s answer).
- `ptrtoaddr` yields the same integer and records nothing (address capture only,
  per LangRef).

### R-INTTOPTR

`inttoptr i` yields `Ptr(wildcard(snapshot), i)` where `snapshot` is the current
generation of `ξ`, exactly as in `llubi`. A later access is admitted only if
some exposed token at that address is live at the access. Consequently an
integer derived from a dead range never re-opens access to a later range, and an
integer derived from object A never accesses object B even if the placement
co-located them.

### R-ICMP

`icmp` compares `addr` values as integers (`ptrtoaddr` semantics, LangRef). No
liveness, provenance or group information is consulted; therefore every
observation of the same two values agrees in the execution.

### R-COPY

`memcpy`/`memmove`/`memcmp` are byte-wise loads/stores and follow R-LOAD/R-STORE
per byte; address bytes stored and reloaded are bytes like any other.

### R-CALL

A call pushes a new activation with its own placement (R-ENTRY) and its own
`λ`. Pointer values passed as arguments keep their provenance chain (including
`inv` and `ι`), so the callee's accesses are admitted exactly while the caller's
range instance is live. `Π` of the caller is unchanged.

### R-RET / R-RESUME / UNWIND

- `ret`/`resume`: all range instances of the activation end; the frame is
  released. Address values derived from the activation remain defined for
  address computation; accesses through them are the shared model's
  dangling-pointer rules.
- `invoke` whose callee unwinds: frames pop innermost-first; each popped
  activation's ranges end. In the catching activation, `λ` and `Π` are
  unchanged; cleanup code executes `frame.end`s as written. A live range whose
  `end` is missing on a cleanup path simply stays live until function exit
  (sound: it can only reduce reuse).
- `cleanupret`/`catchret` inside one activation do not change `Π`.

### R-SUSPEND / RESUME (coroutines)

A `coro.suspend` is not an exit: the activation's `Π`, `λ`, `μ`, `ξ` are
preserved and restored on resume. A range live across a suspend keeps its value,
provenance and address. Coroutine frame selection is the syntactic query "does
some range of this object have a suspend point in its live region?".

### R-LONGJMP / RETURNS_TWICE

An activation containing a `returns_twice` call site may be re-entered at that
call site. Conservative rule (matching `#196468`/`#196542`): the placement is
fixed (so a second return sees the same addresses), and for the purpose of
M1 and of the commit, every range whose opener may have executed before the call
site is treated as **may-live** at the call site (no co-location across it).
This is the only place where liveness must be approximated; it is conservative
and rare.

### R-DYNALLOCA

Dynamic allocas (non-entry, variable size, under `stacksave`/`stackrestore`,
`inalloca`) keep today's semantics: each execution allocates fresh memory in the
activation's dynamic region; `stackrestore` releases everything allocated after
the matching `stacksave` (addresses may be re-handed). Dynamic objects are
disjoint from the frame region (axiom M3) and from live static objects. No
address fact may be derived from them (no groups, no folds).

### R-UB

Immediate UB is reported for: range re-entry while live; store with no admitting
live range (stale/dead/mismatched/wild); wildcard access without an exposure;
access outside the object with no valid provenance (shared rules). All other
situations are defined or poison (2.4).

## 2.4 UB, poison, defined — summary

| Situation | Result |
| --- | --- |
| load through a live range of the object, inside its extent | defined (unwritten bytes: `undef`) |
| load outside any live range, or through a stale instance | **poison** |
| store/atomic-write outside any live range / stale instance | **UB** |
| access through an object pointer of a ranged object | load poison, store UB |
| access through the implicit range of a range-free object | defined |
| `gep`/`ptrtoint`/`ptrtoaddr`/`icmp`/`select`/`bitcast`/`freeze` on any value, live or dead | defined; the placement's address |
| `frame.end` on a dead or foreign range | no-op |
| `frame.range` re-entered while live | UB (verifier-rejected first) |
| `inttoptr`-derived access without an admitting live exposure | UB |
| address equality observed twice in one execution | identical (one `Π`) |
| equality observed in two different executions | may differ (it is the compiler's choice) |

## 2.5 Placement validity

`Π` is **valid** for an activation iff:

- **(M1) live separation.** For every pair of objects `o1 ≠ o2` with
  `MayCollide(o1,o2)`, the extents `[Π(o1).lo, Π(o1).hi)` and
  `[Π(o2).lo, Π(o2).hi)` are disjoint.
- **(M2) committed separation.** For every pair `o1 ≠ o2` with
  ¬`CoLocatable(o1,o2)` (different non-⊥ groups, or `distinct`), the extents are
  disjoint.
- **(M3) frame separation (shared axiom).** The activation's frame region is
  disjoint from globals, from live heap allocations, from the dynamic-allocation
  area, and from the frames of all other live activations.
- **(M4) alignment.** `Π(o).lo ≡ 0 (mod align(o))`; zero-size objects have an
  unconstrained (possibly non-unique) address.

Notes:

- M1 is what makes "distinct live objects have distinct addresses" true for
  every execution, including when groups are uncommitted or merge objects whose
  ranges were extended after the commit.
- M2 is the only thing folds read. It is *not* implied by M1 (M2 may separate
  objects that never collide — that is exactly what enables folding).
- The machine quantifies over all valid `Π`; therefore a program's behaviour set
  includes every co-location pattern that M1/M2 allow, and a fold that claims
  inequality is sound only if it is implied by M2/M1's constraints (see 2.6).

## 2.6 Behaviour, refinement, and the transformation contract

Define `Beh(P)` as the set of observable behaviours of `P` over all valid
placements (`Π`) and all nondeterminism (`undef`, wildcard resolution). A
transformation `P → P'` is **sound (a refinement)** iff
`Beh(P') ⊆ Beh(P)`. The following rules are the whole contract; each is used
by a class of passes.

### 2.6.1 Folds (read-only)

A fold replaces an `icmp` with a constant. It is sound iff the constant is
implied by the *committed* facts of `P'` (in fact of `P`, but AGS never weakens
them):

- `distinct(o)` where `p ∈ o` and `q ∉ o`, or `G(o1) ≠ G(o2)` (both non-⊥), plus
  the in-bounds offset/size side conditions → `icmp eq p q` is `false` in every
  valid placement;
- same object, equal constant offsets → `true`; different in-bounds constant
  offsets → `false` (this one depends on object identity: see 2.6.4);
- cross-storage-class (object vs global / live heap / dynamic alloca /
  `byval`/`dereferenceable` argument storage) → `false` (M3 and the shared
  model);
- everything else: no fold.

Folds **never write IR state**. No tag is added, no marker is inserted, no
group is changed. This is the property that makes `#131927` and `#169361`
impossible: there is no fold-created justification to delete.

A consequence worth stating explicitly: a pair that the *liveness* relation
forces apart (a `MayCollide` pair, e.g. `#132085`) is **not** foldable while
uncommitted, precisely because the liveness fact is revocable — a later range
change can remove the collision (F6). The default pipeline runs `frame-commit`
before folding, and the commit materializes every **fold-relevant** such pair —
one that the function actually compares — as different groups; from then on the
comparison folds (F3) and the fact is permanent. A `MayCollide` pair that no
comparison uses is **not** materialized: M1 already keeps the layout from
co-locating it while the overlap lasts, and once the overlap disappears (a legal
shrink or dead-path deletion) the pair can share storage again — no separation
is fossilized for a pair that no fold needs. Passes that create objects after
the commit (2.6.8) run the commit again before folding them. An uncommitted
object is therefore a missed fold, never a wrong one.

### 2.6.2 Extend a range

Moving an opener earlier, an end later, or deleting an end: always sound
*semantically*. Accesses become more defined and M1 can only grow (more
separation constraints, handled by the layout). No group change is needed: M1
is re-checked by the layout, which simply refuses to co-locate the new
collisions. The edit must also keep the IR well-formed: if the extended region
overlaps another range of the same object, the pass must merge the two periods
into one range rather than leave two overlapping ranges (`03` §3.3.7).

### 2.6.3 Shrink a range

Moving an opener later or an end earlier is **not** sound in general:

- it turns defined accesses into poison/UB (target gains behaviours);
- it can remove a `MayCollide` pair, so a surviving comparison of the object's
  address with a formerly-colliding object can change from forced-false to
  placement-dependent (Ralf Jung's monotonicity rule, `04` C2).

It is therefore allowed only when the pass proves **both**:

1. the removed part contains no access to the object (no load/store/memintrinsic
   through the object's provenance on any path);
2. for every object `o'` that was colliding with `o` only inside the removed
   part: every surviving address observation connecting them is dead, or
   `¬CoLocatable(o,o')` is already committed (the fold-relevant pairs are
   materialized by the default commit), or the pass commits it now by
   **splitting `o`'s group** (a refinement, always available).

In practice condition 2 is free for any pair the commit had seen, so the
common case reduces to the no-access proof, exactly like a store's lifetime
being shortened by DSE.

### 2.6.4 Split an object

Two forms:

- **Sub-extent split** (SROA): replace `%o` by `frame.range(%o, off_i, size_i)`
  for the pieces. The object and its groups are unchanged; relative offsets are
  preserved; every fact about `%o` remains true. Always sound.
- **Independent split**: replace `%o` by new objects `%o_i`. This changes
  object identity: relative offsets between pieces are no longer fixed and
  comparisons that involved them can change. Allowed only when the object's
  address is **unobserved** (no `icmp`/`ptrtoint`/`ptrtoaddr`, no
  address-capturing call, no escaping store of the pointer) **and** no fold
  consumed its last observation. The pieces **inherit the parent's group and
  `distinct`**, which preserves every separation the parent had (so a fold that
  used the parent's group difference stays true). Fresh groups for the pieces
  are also sound (strictly more separation) but lose the parent's sharing
  opportunities; joining any *other* existing group is not allowed, because a
  "syntactically unobserved" group member may have been the comparand of a fold
  whose observation was already consumed (2.6.6).

  The fold interaction is the subtle one: a same-object offset comparison
  (`gep %o,0` vs `gep %o,4`) can be folded and thereby erase the observation.
  AGS resolves this conservatively: **the middle end does not fold
  same-object different-offset comparisons; they are evaluated by the
  machine/late passes** (an equality of two in-bounds pointers into one object
  with different offsets is `false` in every placement, but the fact depends on
  the object never being split, which is exactly what the deferred fold makes
  visible to the splitting pass). The cheap and common cases (`p == p`,
  `gep o,0 == o`) are pure SSA/arithmetic and stay).

### 2.6.5 Merge or delete objects

Replacing one object by another (RAUW) or deleting an object with live uses is
allowed only for **unobserved** objects and changes nothing else: the surviving
object keeps its group. Two same-group objects may be *co-located* by the layout
(that is the group's meaning) but never fused into one declaration. Deleting an
object whose value is unused is always sound; its groups vanish with it.

### 2.6.6 The commit is a refinement

`frame-commit` may:

- assign a group `g` to an uncommitted object `o` (including a fresh group);
- split an existing group `g1` into `g1a`, `g1b` (replacing the operand on a
  subset of objects);
- set `distinct` on an object.

It may **not** merge two different non-⊥ groups, move an object to another
existing group, or clear `distinct` or a group.

*Why assignment is a refinement.* Before: `o` is co-locatable with every
non-distinct object (2.2.3). After: `o` is co-locatable with the members of `g`
and with uncommitted objects; `g`'s members are a subset of the previous set, so
every placement that was legal for the new program was legal for the old one
(`Beh` shrinks). *Why splitting is a refinement.* Two objects that shared a
group could co-locate; after the split they cannot (if separated) — again only
removing freedom. *Why `distinct` is a refinement.* It removes co-locations.

Consequently, any fold performed after a commit reads facts that remain true for
the rest of the compilation (groups can only get finer). This is the stability
argument in full (see `04` §4.3 for the lemma list).

### 2.6.7 Inlining

The inliner must preserve all cross-frame facts. Before inlining, an object of
the callee and an object of the caller live at different addresses (M3), so any
comparison between them is `false`. After inlining both objects are in one
function, and if they were placed in the same group they could co-locate.

Rule: the inliner maps each callee **group injectively** to a group of the
caller (fresh or existing), and it may merge a callee group `gc` into a caller
group `gk` only if **every object in `gc` and in `gk` is address-unobserved**
(no `icmp`/`ptrtoint`/`ptrtoaddr`, no address-capturing call, no escaping store
of the pointer, in the merged function). Otherwise `gc` gets a **fresh** group.
`distinct` objects keep `distinct` and get fresh groups. Uncommitted callee
objects become uncommitted caller objects until the next commit.

- *Why the rule is needed.* A comparison between a callee object and a caller
  object was forced-false before inlining; co-locating them could make it true
  (a behaviour the source program does not have). Address-unobserved objects
  cannot be involved in such a comparison, so merging them changes nothing.
- *Why it is not too expensive.* Objects that may be live together are already
  separated by M1, so the rule only bites disjoint-range observed objects; those
  are exactly the ones whose equality is observable and must be preserved.
  `captures(address)`/`nocapture` precision (`captures` framework) can refine
  "address-unobserved" as frontends annotate.
- The inliner inserts `frame.end` for callee ranges live at return (one per exit
  path, exactly as it inserts `lifetime.end` today); if it cannot insert one
  (critical edges, `musttail`), it leaves the range live (a widening, sound).

### 2.6.8 After the commit: late-created objects

Passes that create objects (inlining, unrolling, versioning, heap-to-stack)
create them **uncommitted**, unless they assign groups using the same rules.
Uncommitted objects:

- may co-locate with any other non-`distinct` object — grouped or uncommitted —
  as long as M1 does not force separation (the wildcard rule of 2.2.3);
- enable no folds (there is no committed fact to read);
- are left uncommitted by a `frame-commit` run unless they are touched by a
  fold-relevant edge (2.7) or a producer commits them explicitly.

The pipeline runs `frame-commit` again after late object-creating passes when
folds are wanted; a run never changes existing groups.

## 2.7 The `frame-commit` pass

Input: a function whose objects may be uncommitted. Output: the same function
with group operands on the objects it commits. Algorithm (deterministic):

1. Collect the uncommitted objects `U`. If `U` is empty, stop.
2. Compute `MayCollide` among them (a safe over-approximation may be used: it
   can only add conflicts). An edge `(o1,o2)` is **fold-relevant** iff
   `MayCollide(o1,o2)` **and** the function contains a live equality/inequality
   comparison between the two objects (directly, or through `ptrtoint` values
   that can be re-fused) **that satisfies the fold side conditions**
   (`computePointerICmp`: known non-zero sizes, constant offsets, in-bounds
   distance). A comparison that is dead, or that cannot be folded in the current
   IR, does not justify a permanent separation: it is evaluated at run time, and
   a later re-run of the commit (after the operands have been canonicalized)
   materializes the pair if it becomes foldable. Only fold-relevant edges are
   materialized as groups:
   - correctness does not depend on the group, because M1 already forces the
     layout to separate a `MayCollide` pair while the overlap lasts;
   - a `MayCollide` pair that no comparison uses is deliberately **not**
     materialized, so that if the overlap later disappears (a legal range
     shrink, dead-path deletion) the pair can share storage again — no
     separation is fossilized for a pair no fold needs;
   - a fold-relevant pair *is* materialized, and then the separation must
     persist for the fold to stay sound (`#131927`, `#169361`).
   Existing groups and `distinct` are pre-coloured constraints, not nodes to
   recolour.
3. Objects not touched by any fold-relevant edge are **left uncommitted** by
   default (the wildcard state: they may co-locate with anything non-`distinct`,
   M1 still protects every overlap, and no fold claims anything about them). A
   producer or a cost model may commit them anyway, e.g. to fix a deterministic
   sharing class or to obtain folds against a `distinct` object.
4. For the objects touched by fold-relevant edges, compute a proper
   **colouring** in deterministic (definition) order over the palette = the
   existing groups plus fresh colours:
   - a colour is *compatible* with `o` iff none of its members has a
     fold-relevant edge to `o`;
   - the first compatible existing group in definition order wins (this keeps
     co-location with that group's members; a cost model may choose a different
     compatible group);
   - if no existing group is compatible, `o` starts a **fresh colour**; objects
     processed earlier in the same run may share that fresh colour when they are
     pairwise compatible (this preserves their sharing).
   Every fold-relevant edge therefore ends up between different colours; that
   colour difference is the committed fact (F3) and it survives every later
   transformation. `MayCollide` pairs that are not fold-relevant are *not*
   colour-constraints — the layout's M1 handles them and they may share as soon
   as the overlap is gone.
5. Rewrite the objects' group operands accordingly. `distinct` is never added
   here unless a frontend requested it (2.7.1).

Three properties of this default deserve emphasis:

- **The choice is driven by comparisons, not by liveness alone.** A pair is
  coloured apart exactly when it may collide *and* some live comparison folds
  with it, so the project rule "a comparison folds to `false` only when the live
  ranges overlap" is the default, and the fold is stable: the colour difference
  survives any later range change (`#131927`, `#169361`).
- **Later optimizations cannot invalidate anything.** If a later transformation
  removes a `MayCollide` edge: a fold-relevant pair keeps its colour difference
  (that is what makes the already-folded constant sound, and the cost is at most
  one unreclaimed slot); a non-fold-relevant pair was never separated, so the
  layout simply merges it as soon as M1 stops requiring separation. Groups are
  never re-merged in either case, which is what keeps every performed fold
  stable.
- **A partition cannot keep every sharing option.** A fold-relevant edge is a
  pairwise requirement; a partition represents it by putting the two objects in
  different colours, and an object that is touched by such an edge and
  compatible with several colours can only keep co-location with one of them
  ("same address" is an equivalence relation within one execution; AGS has no
  pairwise-separation primitive). Objects untouched by fold-relevant edges stay
  `⊥` and keep all their sharing options, so the cost is confined to the objects
  that need folding. Choosing compatible existing colours first minimizes it;
  the residue is a colouring-quality question, the same one every stack colourer
  faces.

`frame-commit` is idempotent, monotone, and cheap: one `MayCollide` computation,
a scan for live comparisons, and a greedy colouring. Its quality (how much
storage sharing it finds) is a pure optimization quality; its correctness (never
co-locating a `MayCollide` pair on a path where a fold claimed otherwise) is
enforced by the commit and by the layout's M1.

Optional frontend control: a frontend that knows better can emit groups itself,
can mark objects `distinct`, and can ask the commit to be conservative for
specific objects (the default already is).

### 2.7.1 When is `distinct` set?

`distinct` is a **declaration, not a conclusion**. It is set exactly by:

1. **the producer** (frontend or IR generator) at construction time, for objects
   whose address the source language requires to be unique (GC roots,
   `swifterror`, a "must not coalesce" request), or when the producer wants the
   guarantee to hold even against objects that are not yet committed;
2. **`frame-commit`**, optionally, as a monotone strengthening of an object that
   must be separated even from objects that remain uncommitted or that later
   passes create uncommitted. The default algorithm above does not use it: for
   every fold the default policy performs, a different non-⊥ group is enough.

It is **never** set by a folding or simplification pass, and it is never
cleared. A fold that needs separation reads an existing group difference or an
existing `distinct`; if neither is present, the fold is not performed (F5/F6).
This is the deliberate difference from the tag proposals in which the folding
transform added the tag. Clone/inlining copies the flag; merging an object into
another is allowed only for address-unobserved objects and, if the merged-away
object was `distinct`, the surviving object is set `distinct` as well.

## 2.8 Worked traces

### 2.8.1 `#45725` revisited

Two objects, disjoint declared ranges, the comparison survives out of line:

- Uncommitted or merged-group (legacy IR, and the default for non-colliding
  pairs): `MayCollide` is false, the objects may co-locate; the direct
  comparison is not folded; `@compare` and the direct comparison read the same
  `Π`; the mixed output `f(true); f(false)` is impossible.
- Committed separated (the commit materializes a `MayCollide` pair as different
  groups; a frontend or the optional cost-modeled policy can do the same for a
  disjoint pair): the direct comparison folds to `false`; `Π` must separate the
  two extents (M2), so `@compare` returns `false` too.

### 2.8.2 `#169361` (behaviour depends on never-executed code)

```llvm
%1 = icmp ne ptr %p, %q
call void @llvm.assume(i1 %1)
br i1 %1, label %bb2, label %bb1
bb1:   ; reachable only if %p == %q; contains start(%p);start(%q);end(%q);end(%p)
```

Under AGS: the two objects `MayCollide` inside `bb1`, so the commit separates
them (different groups) *whenever it runs, regardless of `bb1` being dead*. The
fold of `%1` to `true` is then justified by the committed partition, which is
not affected by deleting `bb1`. If the commit instead merged them (because the
overlap is dead), no fold is performed: the comparison is evaluated by the
machine; `assume` makes the equal case UB, and the program is consistent. The
dependency on never-executed code is either materialized (groups) or absent (no
fold); it is never invisible.

### 2.8.3 `#132085`

Overlapping ranges: `MayCollide` is true, so M1 forbids co-location in every
valid placement (the verifier rejects a layout that co-locates them, see `03`
§3.4), and the commit separates them. The comparison is `false` and the layout
agrees. The clobbering-store variant is impossible because the two objects'
live ranges cover the same bytes in overlapping time and are therefore at
disjoint addresses.

### 2.8.4 The inlined self-assignment fold

After inlining, `%this` and `%s` are caller objects with overlapping live ranges
(`MayCollide` true) → separated by the commit → `icmp eq` folds to `false` and
the placement really separates them. Any out-of-line copy of the comparison
reads the same placement. No escape or lifetime precondition is involved; this
is the fold that `rust#107975` measured as necessary.
