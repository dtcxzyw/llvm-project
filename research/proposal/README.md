# Scoped Locals with Value Liveness (SLV)

This is the complete design document set for replacing `alloca` together with
`llvm.lifetime.start` and `llvm.lifetime.end` as the representation of
statically allocated stack variables. The checkout is LLVM 24.0.0git from
October 2026, and the authoritative problem description is the dossier in
`research/problem/`.

## 1. The idea in plain words

A local variable in the source language has a *lifetime* that the frontend
knows: the object exists from its declaration to the end of its scope, and
while it exists the language requires that it not share its address with
another live object. Separately, the *values* stored in that local are
meaningful only during a smaller region of the program: from a write to the
last read that can observe that write. These two regions answer two different
questions.

The language's distinct-address rule is about the first region. It matters only
where the address can actually be observed, and it is the only basis on which
the compiler may fold a pointer comparison. The storage-reuse question is about
the second region: two locals can share bytes exactly when no read through one
of them can observe a write through the other, and when sharing cannot be
noticed through any address observation.

Older designs, including the current `alloca` plus `lifetime` model, mix these
two questions. That confusion is the root of the bug family we are fixing: a
pass either folds a comparison using the declared lifetime and then the backend
overlaps the objects anyway, or a pass overlaps objects using use-based
liveness and thereby changes the meaning of an observation.

This proposal separates the two questions with two explicit liveness notions
per local and one observability fact, all derived from the IR:

- a **scope**, declared by the frontend, which is the language lifetime; it
  determines when accesses are valid and when the language requires distinct
  addresses;
- a **conflict relation** between two sites, computed exactly from their
  accesses, which says whether a read through one site can observe a write
  through the other when they share bytes; it determines when storage may be
  shared;
- **observability**, computed from the uses of the object's handle, which says
  whether its address can be seen at all; it determines which identity
  constraints are real.

The payoff is that a local whose address is never observed can share storage
with another such local whenever no read through one can observe a write
through the other, without the frontend having to pretend that the variable
dies early, and a local whose address is observed keeps the full language
guarantee for exactly as long as the guarantee can be seen.

## 2. The model in eight statements

1. **Site.** A local is introduced by one `frame.local` instruction, which
   denotes one frame slot per activation and returns the access handle. The
   site is the storage identity; every dynamic execution of the site shares the
   slot's address, but gets a fresh instance token.
2. **Scope.** `frame.local` opens the scope and `frame.end` closes it. Accesses
   through the handle are valid while the scope is live; after the scope ends,
   loads are poison and stores are undefined behaviour, but address
   computation stays defined. Missing ends widen the scope to the function
   exit. Multiple ends (one per exit path) are allowed.
3. **Value conflict.** Two sites conflict when, if they shared bytes, some
   execution could read through one of them and observe a write through the
   other. This is decided exactly from the sites' accesses by tracking which of
   the two was the last writer of the shared bytes; it is not part of the step
   semantics, only a property used by the layout.
4. **Observability.** A site is observed when its handle participates in an
   `icmp`, `ptrtoint`, `ptrtoaddr`, an address-capturing call, an escaping
   store of the pointer, or a return of the pointer. Observability is a
   property of the current IR and is checked at the moment a transformation
   needs it, exactly like existing escape predicates.
5. **Placement rules.** One placement per activation must satisfy:
   - **Value rule**: two sites that conflict, in the sense of statement 3,
     must have disjoint extents. This is what keeps a read through one object
     from observing a write through another.
   - **Identity rule**: two observed sites whose scopes can be simultaneously
     live must have disjoint extents. This is the language's distinct-address
     guarantee, enforced only where it can be seen.
   - **Exposure rule**: while the scope of an observed site is live, no other
     site accesses the shared bytes. This keeps an access made through the
     exposed address from reading or clobbering another object's data.
   - **`distinct`**: a site marked `distinct` is disjoint from everything.
   - **Frames and alignment**: the activation's frame is disjoint from globals,
     live heap, the dynamic allocation area, and other live frames, and all
     extents respect alignment.
6. **Folds.** A comparison of two pointers that resolve to the same root site
   folds by constant-offset arithmetic and needs no other fact. A comparison
   of pointers that resolve to different root sites folds `eq` to `false`
   exactly when `Overlap` holds for the two scopes and both pointers are in
   bounds of their sites. Nothing else folds. A fold writes no instruction and
   leaves no state.
7. **Reuse.** The layout places sites so that the rules above are respected,
   and otherwise shares bytes as aggressively as its packing allows. The
   certificate recomputes the rules from the final IR and the emitted layout,
   so reuse is an exact, verifiable computation rather than a best-effort
   colouring.
8. **No state to maintain.** There is no constraint instruction, no tag, no
   commit pass, and no fold bookkeeping. The only IR facts are the sites, their
   scopes, `renew`, and `distinct`.

## 3. Why the frontend does not have to make a choice

Consider `int a[100]; int b[100];` declared at the top of a function and
filled by two separate loops. The language says both objects are alive for the
whole block and therefore have distinct addresses; but if nothing ever observes
their addresses, the as-if rule permits the implementation to place them at
the same address as long as no value flows between them.

With the model above the frontend emits the honest scopes: both
`frame.local` instructions at the declarations and both `frame.end`
instructions at the end of the block. It does not narrow anything. The layout
then derives from the accesses that no read through `a` can observe a write
through `b` or the other way around; neither site is observed, so the identity
and exposure rules do not apply either, and the two arrays may share storage. The payload is that the frontend does not
need an escape analysis, does not need to invent early scope ends, and cannot
accidentally destroy a language guarantee, because the identity rule fires
automatically as soon as somebody observes an address.

If, on the other hand, `a` is read after `b` has been written, then a read
through `a` would observe `b`'s write and the two sites conflict; no
representation can merge them, and the model reports exactly that. The frontend
does not have to do anything special.

The same mechanism answers the historically hard cases:

- `#45725`: the two addresses are compared. Both sites are observed, the
  comparison makes their scopes overlap for identity purposes, and the
  identity rule forces separation. The comparison can be folded to `false`
  because `Overlap` holds, and if the comparison is deleted later, no surviving
  observation prohibits merging anymore, so the folded value cannot be
  contradicted.
- `#132085`: the two objects are written and read in an interleaved way, so
  they conflict, the value rule forces separation, and the first-use shrink
  that caused the bug does not exist in this model at all.
- C5 (`p_x` and `p_y` escape and are compared after their scopes end): the
  scopes do not overlap, so the identity rule does not apply; the value live
  traces do not conflict, so the value rule permits sharing; the comparison at
  the end reads the placement and may legitimately print `true`.

## 4. The frontend's needs

| Need | How the model serves it |
| --- | --- |
| Reuse across declared scopes | the conflict relation is computed exactly, and non-conflicting sites share storage |
| `&a == &b` folds for overlapping lifetimes | observed sites with overlapping scopes are separated, so the comparison folds to `false` |
| Consistent pointers for dead objects | one placement per activation; every channel reads the same placement |
| Freshness per scope | each execution of a scope produces a fresh token; a stale handle cannot access a later instance |
| Stable addresses inside a scope | the site owns one frame slot per activation |
| Freedom when addresses are unobserved | the identity and exposure rules do not fire, so sharing follows value liveness |
| No surprises | scopes only grow; a shrink needs the no-access and unobserved conditions |
| Minimal frontend work | the frontend emits the language lifetime, nothing else; no narrowing and no escape analysis is required for correctness |

## 5. Requirements compliance

The requirement identifiers R1-R10 and C1-C15 are those of
`research/problem/04`.

| Requirement | How it is satisfied |
| --- | --- |
| R1, lifetimes computable from the IR without walking uses | scopes are operand-defined instructions; the relations the verifier and the layout use are computed from the control-flow graph, never by searching for markers through an object's uses |
| R2, non-overlapping lifetimes may share | the layout shares every pair that the three placement rules permit |
| R3, overlapping lifetimes must not share | the identity rule forbids sharing of observed, scope-overlapping sites; the value rule forbids sharing of value-conflicting sites; the certificate re-checks both |
| R4, static frame | sites are frame slots assigned by the layout at code generation; there is no run-time growth for normal locals |
| R5, inlining does not bloat the stack | the layout runs on the final IR and shares across call sites; the inliner preserves cross-frame facts by extending observed caller scopes, which is a bounded, per-site edit |
| R6, consistent address semantics | one placement per activation; folds are exact facts (`Overlap` or offset arithmetic) and folds write no state |
| R7, reliable reuse and optimizer integration | the merge condition is the exact value rule plus the exact identity and exposure rules; the layout is deterministic and the certificate recomputes the conditions |
| R8, exception handling | scopes are closed on cleanup paths; a missing end widens; unwinding ends the instances of the popped activation |
| R9, compatibility and upgrade | `frame-upgrade` converts all existing `alloca` and `lifetime` IR; frontends and backends keep working through the new instruction set and the upgrade path |
| R10, operational semantics | the stepwise machine is `02`, and the llubi extension plan is `06` |
| C1, no peeking into the future | access validity depends only on the declared scope; observability and value liveness are used by transformations, not by the step rules |
| C2, all observations agree | one placement is chosen per activation, and every channel reads it |
| C3, lifetimes are prescriptive | the frontend prescribes the scope, which is the language lifetime and is never widened or narrowed by the compiler for observed sites |
| C4, escaped live allocations are pairwise distinct | the identity rule separates every pair of observed sites whose scopes can be live together |
| C5, coalescing of escaped allocations is a feature | the identity rule does not fire when the scopes cannot overlap, so the C5 example may coalesce |
| C6, no pointer zapping | address computation on dead handles stays defined; only accesses become poison or undefined behaviour |
| C7, verifier-enforceable and pass-satisfiable | the verifier rules have producer-side repairs; the general verification algorithm is in `03` |
| C8, dynamic allocas | dynamic and non-entry allocas are outside the model and keep their current semantics |
| C9, EH, coroutines, `setjmp` | cleanup paths close scopes; cross-suspend objects move to the coroutine frame; `returns_twice` uses synthetic edges and merges nothing |
| C10, sanitizers | scopes are the poison and unpoison brackets; the `#157852` poison convention is unchanged |
| C11, frontend languages | the mapping for C, C++, Rust, Julia, Swift, `structured.alloca`, `parallel_alloca` and MLIR is in `05` |
| C12, compatibility and coexistence | `frame-upgrade` handles all existing IR, and structured and parallel allocations are expressed as sites (see `06`) |
| C13, no regression of compile time or optimization | folds are pure and exact, reuse is exact, and the analyses are the per-site traversals of `03`, which are linear in the program with a small bitset factor; measurements are listed in `06` |
| C14, stack and heap stay aligned | after allocation the handle follows the shared provenance rules; only the allocation, scope and reuse rules are stack-specific |
| C15, one live range per value | statically distinct ranges are distinct sites, hence distinct SSA values; a loop site is one declared range whose executions get fresh tokens; `renew` introduces a new value for a new lifetime in the same storage |

## 6. What this design deletes

- `alloca` and `llvm.lifetime` as the local's representation, replaced by
  `frame.local` and `frame.end`.
- The single undifferentiated lifetime, replaced by the scope plus the value
  live range.
- The constraint instruction, the fold-created tag, the commit pass and the
  colouring policy: a fold is an exact fact and writes nothing.
- The may-live approximation: `Overlap` is exact, and value conflicts are
  exact; conservative bitset filters are allowed only as negative prefilters.
- The first-use shrink and every other heuristic that derives a lifetime from
  uses: value liveness never changes a scope.
- Sub-extents: a site is atomic, and same-address nesting is expressed with
  `renew`.

## 7. Decisions and boundaries

1. **The frontend declares only the language lifetime.** It does not narrow
   scopes and does not perform escape analysis for correctness. The compiler
   derives value liveness and observability, and both are exact.
2. **A fold is a pure simplification.** There is no state to maintain, and the
   stability argument in `02` shows that no folded value can be contradicted.
3. **Observed sites are conservative.** Two observed sites whose scopes can
   overlap are separated even if no comparison of them is visible, because
   their addresses may be compared after flowing through memory. This is the
   only conservative point in the model.
4. **Dynamic allocas, VLAs, `stacksave` and `stackrestore` are outside the
   model** and keep the shared semantics. Promoting one to a site is allowed
   only when per-instance address identity is unobservable.
5. **Coroutine and sanitizer interactions** are defined: cross-suspend objects
   move to the coroutine frame, and scopes are the sanitizer brackets.
6. **`distinct` is the only extra-strength declaration**; everything else is
   derived.

## 8. Document map

| File | Contents |
| --- | --- |
| `01-model.md` | Entities, IR, the three static facts, placement rules, examples, boundaries |
| `02-operational-semantics.md` | The stepwise machine, UB and poison, transformation contract, stability lemmas, worked traces |
| `03-verifier-and-layout.md` | Verifier rules, the general verification algorithm, layout and certificate, checkers |
| `04-addresses-and-folds.md` | Address algebra, fold matrix, stability, catalogue mapping |
| `05-optimizations-and-frontends.md` | Alias analysis, pass obligations, inliner, frontends, dynamic allocas |
| `06-upgrade-and-validation.md` | `frame-upgrade`, deprecation, llubi, tests, measurements |

## 9. Validation status

The design in this document set is new; the executable prototypes and corpus
scripts under `work/review/` were written for earlier variants and must be
adapted and re-run. The acceptance plan, including the llubi enumerating mode,
the compiler tests and the performance measurements, is in `06`. Every claim in
this README that is not yet measured is marked as a design argument rather than
an observation.
