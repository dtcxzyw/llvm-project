# 02 — Operational Semantics

A stepwise abstract machine for the IR of `01`. Sections: configuration,
step rules, UB/poison, transformation contract, stability lemmas, worked
traces.

## 2.1 Configuration

```
⟨ K, μ, ξ, π, ιn ⟩
```

- **K** — call stack of **activations**; an activation is
  `α = ⟨ f, Π, λ, ρ, ιn ⟩`:
  - `Π : RootSite(f) → [lo, hi)` — the placement, chosen once at activation
    entry (`renew` addresses are derived, not placed);
  - `λ : Site(f) → InstanceToken?` — the live instance of each site;
  - `ρ` — SSA environment; `ιn` — program point.
- **μ** — memory: `(activation, root site, byte offset) → undef | byte`;
  heap and globals follow the shared model.
- **ξ** — the exposure map for `ptrtoint`/`inttoptr`: addresses → sets of
  admitting instance tokens, with a snapshot generation (as in `llubi`).
- **π** — current thread.

Values: a pointer is `Ptr(⟨inv, root, token?, off⟩)`, where `inv` is the owning
activation, `root` a root site, `token` the instance whose token admits access
(absent for foreign pointers), and `off` a constant offset.
`addr = Π(root).lo + off` for stack handles; renew handles resolve to their
operand's root and offset.

## 2.2 Step rules

### R-ENTRY

Push an activation. Choose `Π` nondeterministically among the placements
satisfying M1–M4 (`01` §1.5), with `Overlap` computed exactly from the function
(`01` §1.4). Bind handles as they are produced. This is the only address
nondeterminism, chosen once.

### R-LOCAL

`%p = frame.local T, align A`:

1. if the site's token is live (re-entry, forbidden statically by V3) → UB;
2. fresh token `ι`; `λ(site) := ι`;
3. **reset** `μ` on the site's extent to `undef`;
4. bind `%p` to `Ptr(⟨f, site, ι, 0⟩)`.

### R-RENEW

`%t = frame.local T, align A, renew(%q)` with `%q = Ptr(⟨f, root, ιq, offq⟩)`:

1. `ιq` must be live (`λ` of the owning activation maps the site to it);
   otherwise **UB** (statically rejected when not `LiveAt`, V4);
2. fresh token `ι`; `λ(t_site) := ι`;
3. reset `μ` on `[offq, offq+|T|)` of `root` to `undef`;
4. bind `%t` to `Ptr(⟨f, root, ι, offq⟩)`.

### R-END

`frame.end %p` with `%p = Ptr(⟨f, root, ι, off⟩)` whose token belongs to a site
`t`:

- if `λ(t) = ι` → `λ(t) := none`, **and additionally every live descendant
  renewal of `t` ends** (recursively);
- otherwise (already ended, or `poison`) → no-op. Bytes are not touched.

Ending an ancestor therefore cannot leave a renewal live; together with V4
(every renewal use requires its ancestors live) a renewal family is live only
while its root is live.

### R-LOAD / R-STORE

`%p = Ptr(⟨inv, root, ι?, off⟩, a)`:

- `ι ≠ none`: admitted iff the owning activation's `λ` maps the token's site to
  `ι` **and** `[off, off+size)` lies inside the token's scope extent;
- foreign pointer (`ι = none`, not a wildcard): shared model;
- wildcard (`inttoptr`): admitted iff `ξ` records an exposed token at `a` that
  is live at the access.

Admitted → a load returns the bytes (unwritten bytes `undef`), a store writes.
Not admitted → **load: poison; store/atomic: UB**. Atomics use the same test.

### R-GEP / R-BITCAST / R-SELECT / R-PHI / R-FREEZE

Pure: keep `⟨inv, root, token, off⟩` (GEP adds a constant offset). `freeze` of
a `poison` pointer yields some fixed foreign value. Nothing consults liveness.

### R-ICMP

Compares `addr` values as integers (`ptrtoaddr` semantics). Two handles of one
root compare by offsets regardless of token state; two handles of different
roots compare by the placement; dead tokens do not change the answer.

### R-PTRTOINT / R-PTRTOADDR

`ptrtoint` yields `addr` and records in `ξ` the tokens admitting that address
now: for a stack handle, its token (if live) or the tokens live at the
exposure; a foreign pointer follows the shared model. `ptrtoaddr` yields the
integer and records nothing.

### R-INTTOPTR

`Ptr(wildcard(snapshot), i)`: access admitted iff some recorded token at that
address is live; an integer exposed while a site was dead grants no access to
its later instances. This is the `#230810` rule.

### R-CALL / R-RET / R-UNWIND / R-SUSPEND / R-LONGJMP

- Call: new activation, own `Π`; handles keep `⟨inv, root, token⟩`, so callee
  accesses are admitted while the caller's instance is live.
- Return: all instances of the activation end; frame released; addresses of
  dead handles remain defined.
- Unwind: frames pop innermost-first; landing pads keep `Π` and `λ`; cleanup
  code runs the `frame.end`s it has; missing ends widen (sound).
- Coroutine suspend: `Π, λ, μ, ξ` preserved; a scope across a suspend keeps its
  handle and address.
- `returns_twice`/`longjmp`: a `longjmp` does not execute intervening ends;
  it resumes the continuation of the `setjmp` call. Because the resumption is
  not a CFG edge, the machine and the verifier are **totally conservative** in
  any function containing a `returns_twice` call:
  - for V3/`Overlap`, a synthetic edge is added from every call instruction
    (any call may `longjmp`) to the continuation of every `returns_twice` call
    in the function; a site whose opener can be re-entered through such an edge
    is rejected (the producer widens it);
  - the layout merges nothing across such a call: with the synthetic edges,
    every scope that can be open at the call is `Overlap` with every scope
    opened on a path from the `setjmp` continuation;
  - a `longjmp` that resumes with an instance live and then re-enters an
    opener is UB (R-LOCAL step 1), which is the C "indeterminate" region.
  Rare, defined, and cheap.

### R-DYNALLOCA

Dynamic allocas (non-constant size, `stacksave`/`stackrestore`) are the shared
model, unchanged: runtime-sized storage in the activation's dynamic area,
disjoint from the static frame while live. They carry no scopes, no `distinct`,
and participate in no fold except the permanent cross-class fact
(`04` §4.1 item 5).

### Remaining forms

| Form | Rule |
| --- | --- |
| atomics (`atomicrmw`, `cmpxchg`, atomic load/store) | R-LOAD/R-STORE admission; atomicity is the shared model's |
| vectors of pointers | values are lane-wise; no cross-site fold (no constant per-lane fact) |
| `memcpy`/`memmove`/`memset`/`memcmp` | byte-wise accesses through the given handles |
| `addrspacecast`, `inttoptr`, masked `ptrmask` | foreign values; shared model |
| GC statepoints, `inalloca`, `swifterror`, MSVC EH | out of scope, shared model |
| inline asm | opaque call; never folded |

## 2.3 UB, poison, defined

| Situation | Result |
| --- | --- |
| access through a live token, in extent | defined (unwritten bytes `undef`) |
| load through a dead/foreign token | **poison** |
| store/atomic through a dead/foreign token | **UB** |
| address computation (`gep`, `ptrtoint`, `ptrtoaddr`, `icmp`, `select`) on any handle | defined; the placement's address |
| `frame.end` on a dead/foreign handle | no-op |
| `<opener>` reached with the site already live (re-entry) | UB; V3 rejects statically |
| `renew` whose operand is not live | UB; V4 rejects statically when not `LiveAt` |
| wildcard access with no live recorded token | UB |
| two observations of one address relation in one execution | identical (one `Π`) |

## 2.4 Transformation contract

`P → P'` is sound iff `Beh(P') ⊆ Beh(P)`, where `Beh` quantifies over all valid
placements and `undef`/wildcard nondeterminism.

### 2.4.1 Folds

A comparison of two pointers that resolve to `(root, constant offset)`:

1. same root → constant by offsets (`true` for equal, `false` for different);
2. different roots, both derived pointers **in bounds** of their extents
   (`0 ≤ off` and `off + access size ≤ extent`, never one-past-the-end) →
   `false` iff `Overlap(root1, root2)`; otherwise no fold. Out-of-bounds
   derived addresses are not constrained by M1 (an extent's neighbor is not
   protected) and never fold;
3. different roots where either is `distinct` → `false` (in bounds) against
   another site; against a **dead** foreign pointer, no fold;
4. either operand foreign / `poison` / unresolvable → `poison` for
   `poison`/`undef`, no fold for foreign;
5. cross-class against a permanent class (global, live heap with allocation
   disjointness, dynamic alloca) → `false` (in bounds); argument storage
   (`byval`, `sret`) is deferred to inlining;
6. vectors → no cross-site folds; `phi`/`select` arms must all agree.

A fold **creates no instruction and leaves no state**. Read-only analyses may
perform it. Same-root offset folds are pure arithmetic.

### 2.4.2 Extending a scope

Opening earlier, ending later, deleting an end: always sound. Accesses become
more defined; `Overlap` can only grow (more M1 separation); no fold is
affected.

### 2.4.3 Shrinking a scope

Opening later / ending earlier is allowed only when **both** hold:

1. the removed part contains no access and no opener of a `renew` child;
2. the site is **address-unobserved**: no surviving `icmp`/`ptrtoint`/
   `ptrtoaddr` of a derived handle, no address-capturing call, no escaping
   store of a handle, no `renew` operand that would be invalidated.

Condition 2 is where the language's "live objects are distinct" lives: the
only channel that could reveal a vanished `Overlap` is an observation, and
observations keep the site observed. The stability argument is Lemma L4.

### 2.4.4 Splitting and merging sites

- **Split** (one site becomes several): allowed only if the site is
  address-unobserved and no `renew` depends on it; the pieces are new sites
  with fresh scopes; every access of the original is rewritten (use closure).
- **Identity merge** (RAUW one root into another): both unobserved, equal
  constant size, `¬Overlap`; the survivor takes `distinct` if either had it;
  accesses are rewritten at the same offsets.
- **Deleting a site**: allowed when it has no uses at all (no accesses, no
  scopes, no renews). Deleting an unused opener/end pair is a shrink and must
  satisfy 2.4.3.

### 2.4.5 Inlining

- Clone sites and scopes of the callee; the cloned scopes live inside the
  inlined region.
- **Preserve cross-frame facts.** The source machine guarantees (M3) that no
  address inside a live caller frame equals an address inside the callee's
  frame, and that guarantee does not depend on how the callee obtained the
  caller address. The inliner therefore uses the **reachability closure**: if
  the callee body contains *any* address observation involving a pointer that
  is not one of its own sites (a comparison, `ptrtoint`/`ptrtoaddr`, capture,
  store, or return of such a pointer — including one loaded from memory,
  passed through a global, or reconstructed from an integer), then **every
  address-observed caller site** is extended over the inlined region (a sound
  extension, 2.4.2). Each such site then `Overlap`s every cloned callee site,
  and M1 preserves all source cross-frame inequalities structurally; no
  constraints and no per-pair enumeration. `captures(address)` narrows which
  caller values the callee can actually reach.
- If the callee contains no such observation, no cross-frame relation was
  observable and nothing needs preservation.
- If an extension would be unbounded (e.g. its end sits in a loop), the
  fallback is to mark the cloned callee sites that are compared/captured
  `distinct` (coarser: those sites stop sharing).
- Scopes live at a return get ends on the exit paths; if impossible
  (`musttail`, critical edges), the scope widens.
- A callee site whose address escapes (stored/returned) keeps its scope; the
  caller treats it as a normal cloned site.

### 2.4.6 Other transformations

- **Late-created sites** (unrolling, SROA pieces, promotion of dynamic
  allocas): created with explicit scopes at their region; accesses rewritten to
  the handle. **Cloning a site creates a new identity**: a transformation that
  duplicates a site (loop unrolling, versioning, block duplication,
  JumpThreading) must preserve the source's address relations. If the site's
  address or the equality of its instances is observable, the transformation
  keeps **one** site (with extra ends per clone) or hoists a root and opens a
  `renew` per clone — `renew` keeps the address. If the site is
  address-unobserved, cloning into independent sites is fine (the layout may
  still co-locate them).
- **Storage-class changes** (heap-to-stack, byval materialization): a pass that
  changes the class of storage must preserve the permanent cross-class facts
  the old class justified: give the resulting site `distinct` or ensure the new
  scopes cover the observations. Moving storage *out* of the frame (stack to
  heap/coroutine) adds allocation-disjointness facts (a refinement); moving it
  *into* the frame can remove the "dead foreign addresses are unrelated" fact
  and therefore needs `distinct` or coverage.
- **Outlining / code extraction**: extracted sites live in the new function;
  caller handles passed in become foreign (argument) pointers. Because
  placements are fixed per activation and never change, a frame that was ever
  live together with the caller's frame remains a disjoint extent afterwards,
  so outlining *adds* M3 disjointness facts: a refinement (L6). (Inlining,
  which removes them, is 2.4.5.)
- **Coroutine splitting**: an object whose address lives across a suspend moves
  to the coroutine frame and **leaves the stack model** (heap-like allocation
  with allocation-disjointness). Its scopes are rebuilt where opener and
  accesses land in one split function (with valid ends); otherwise they are
  dropped and the handle is the address carrier. The splitter must not leave a
  scope spanning two split functions.
- **Sanitizers / SafeStack**: the model site stays the `frame.local`; a pass
  may redirect the physical storage but may not mint a model site from a call
  result or drop a scope silently. Per-byte shadow state over co-located scopes
  is conservative (the instrumentation brackets the union of their extents).

## 2.5 Worked traces

### 2.5.1 `#45725` (disjoint scopes)

The two sites' `Overlap` is false, so no fold happens; the direct comparison
and an opaque `@compare` both read the one placement. Consistent under every
placement; the old `f(true); f(false)` pair cannot be produced.

### 2.5.2 `#132085` (overlapping scopes)

`Overlap` is true → M1 forces separation; no pass may move an end earlier
(2.4.3), so the first-use-style merge is impossible. The comparison folds to
`false` (exact fact).

### 2.5.3 `#169361` (fold then delete the overlap)

With exact `Overlap`, "overlap in a never-executed block" is simply not an
overlap (no execution has both live), so nothing folds and nothing is
invalidated. If the block *is* executed, the pair is genuinely overlapping and
the fold is an exact fact; deleting the block later is a shrink of an observed
site (a comparison observed it) and is rejected or keeps both sites observed.
No separate instruction is needed.

### 2.5.4 `#131927` (deleting an empty range pair)

Deleting an opener/end pair is a shrink: allowed only for address-unobserved
sites with no removed access. Folds are unaffected: they are exact facts of the
old program and no surviving observer can contradict them (L4).

### 2.5.5 `#230810` (exposure across a refresh)

A `ptrtoint` records the live tokens at the exposure; after the scope ends and
a fresh instance opens (a `renew` or a new site), the old integer still carries
the dead token and admits nothing. `inttoptr(ptrtoint(%p))` works while the
instance is live and dies with it.

### 2.5.6 The inlined self-assignment

The caller's `this` site and the inlined temporary's site are both live at the
comparison → `Overlap` → `false`. The inliner writes no constraint; the out-of-
line copy of the comparison (if any) reads the same placement.

## 2.6 Stability lemmas

**L1 (one address state).** `Π` is chosen at activation entry and never
changes; every channel reads it. Repeated observations agree.

**L2 (folds are exact facts of the program).** A fold uses only `Overlap` (a
property of the CFG) or same-root arithmetic (a property of the site). No fold
depends on anything a later transformation can weaken without being observable.

**L3 (sharing is value-safe).** With `¬Overlap(a,b)` for two roots and
co-location, no value flows across the dead family's bytes. Proof: take any
execution and any read of a byte `β` through site `S` at time `t`. `S` is live
at `t`; let `t0` be the opener of the instance that is live at `t` (for a
renewal, the reset it performs covers `β` when `β` is in its extent; for a root
or an ancestor, likewise for its own extent). Any write to `β` by a site `W` of
another root family at time `t1 ∈ (t0, t)` would make `S`'s root and `W`'s root
simultaneously live at `t1` (both instances live), i.e. `Overlap` true,
contradicting that the roots were co-located (M1 forbids co-locating an
`Overlap` pair). Any write before `t0` to the extent was reset by that opener.
Renewals cannot outlive ancestors (V4, R-END), so no descendant write can slip
past the reset either. ∎

**L4 (a fold cannot be contradicted).** A cross-root fold uses only `Overlap`
(in bounds); a same-root fold uses only constant offsets. If a surviving
instruction observes the address relation of the two roots (an
`icmp`/`ptrtoint`/`ptrtoaddr`/capture/store of a handle), both roots are
address-observed, and 2.4.3 forbids shrinking either (the only way to remove
`Overlap`) and 2.4.4 forbids splitting a root (the only way to change its
offsets). If no such instruction survives, no execution can observe the
relation the fold replaced, so the folded value is consistent with every
surviving observation. Therefore no fold needs a witness. New observations are
not created out of nothing: an `icmp` decomposition (`icmp` of a `select`)
presupposes the original comparison; `ptrtoint`-refusion only re-reads an
existing exposure, which is itself an observation; SCEV only combines facts
that already exist.

**L5 (inlining preserves cross-frame facts).** The closure rule of 2.4.5
extends every address-observed caller site over the inlined region, so every
cloned callee site `Overlap`s every caller site whose address the callee could
possibly have reached; M1 separates them in every placement, and the source
M3 inequality survives. Caller sites whose addresses the callee could not
reach were never observable across the frame boundary.

**L6 (outlining is a refinement).** Extracted sites live in the new function's
frame; a frame remains a fixed extent, so a dead frame's region is still
disjoint from the caller's frame (their placements were disjoint while both
were live, and placements never change). The target therefore has strictly
more separation (M3), never less: a refinement.

**L7 (no hidden state).** The only IR-level facts are the scopes and
`distinct`; no pass creates, moves or maintains any fold bookkeeping.

## 2.7 Constraint on the machine's quantifier

The machine's behaviors are all observations under all valid placements. A
compiler transformation is sound when the target's behaviors are a subset. The
layout's particular choice is one behavior; folds are exact for all of them
(`Overlap`) or arithmetic. This is why no witness is needed: a fold removes
placements that no surviving observer can distinguish.
