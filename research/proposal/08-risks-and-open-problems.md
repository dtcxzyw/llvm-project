# 08 — Objections, Decisions, and Scope Boundaries

## 8.1 Objections and rebuttals

**1. "Folds still create state; that is the tag proposal (P4) over again."**
Yes — deliberately, and per pair. The dossier's P4 problems were about a
*global* tag: inlining multiplicity, coarse over-separation, tags lost with
marker pairs, "the fold is not a pure simplification". ESC's constraint is
per pair, clones with its operands, is never removed by simplification, is
entry-scoped (a declaration read at activation entry, `02` §2.2.3), and is
written exactly when the fold happens. The previous
design avoided fold-created state by building a commit pass, a partition, a
fold-relevance gate and a colouring policy; from the frontend's point of view
that machinery serves no language rule. One explicit instruction per folded
comparison is the smaller commitment.

**2. "Folds that need a constraint are not pure simplifications."**
They are refinements: adding a constraint removes placements, and the constant
is true under all remaining ones. Read-only analyses do not do them; mutating
folds do, and that is honest: the fold *is* a layout commitment.

**3. "Residual waste: a constraint whose folded value later dies."**
At most one slot per such fold, and it is a *decision*, not a gap: constraints
are permanent (`02` §2.6.5, `08` §8.2 item 1). Compare the alternatives: not
folding (loses the measured `7zip` optimization), or a commit pass with its own
policies and failure modes.

**4. "The inliner's constraint insertion is conservative."**
It bites only address-observed, disjoint-range pairs; `captures(address)` and
`nocapture` narrow the set over time. The rule itself is fixed and always
correct (insert a constraint), and it pessimizes only stack. Measured on a
minimal shape (four captured 1 KiB locals inlined once) the frame doubles;
unobserved objects keep full cross-call reuse.

**5. "Shrinking is now constrained; does that block DSE-style narrowing?"**
Shrinking an **address-observed** object is not allowed at all (`02` §2.6.3
condition 2): its ranges are the frontend's prescription and its lifetime
carries the language's inequality guarantee. For unobserved objects nothing
changed (the no-access proof suffices). An instrumented checker
(`-verify-frame-shrink`) makes violations visible.

**6. "Observedness appears in split/merge and shrink preconditions, and
observation is erased by folds."**
Fixed by construction: a `frame.separate` constraint *is* an operand use of
both objects, so it keeps them "observed" for the preconditions even after the
comparison folded. The same-object offset fold writes its own offset
observation for exactly this reason, and a shrink is allowed only for
unobserved objects, so an erased observation can never slip through.
Observedness remains a *rewrite precondition*, never a semantic property.

**7. "No sub-extents means SROA loses field-level reuse."**
By decision, an object's identity is atomic: address-unobserved objects can be
split into separate objects freely; address-observed objects keep their
identity, so a dead field's bytes inside a live struct are not reused. This
matches today's SROA, which already refuses to split allocas whose address is
observed by `icmp`/`ptrtoint` (verified in this checkout); frontends that want
field-level reuse declare separate objects or ranges.

**8. "The verifier cannot check the fold⇒constraint discipline."**
Correct, and it is the one core pass obligation. It is local to the fold helper
and testable per fold site; the instrumented checker `-verify-frame-folds`
records each fold and verifies that its constraint exists at the end (a
post-hoc scan of constants is impossible — their operands are gone). The status
quo has no such discipline at all.

**9. "One constraint per compared pair may be numerous (the inliner's O(N·M).)"**
Constraints are tiny entry-block declarations, deduplicated per pair;
the inliner's insertion is bounded by the compared/captured pairs at the call
site. Precision comes from `captures(address)`; the insertion rule itself is
fixed (`02` §2.6.6).

**10. "Ranges are prescriptive, so the compiler cannot improve a too-wide
frontend declaration."**
That is the point: shrinking a declared range changes observable address
relations (`#132085`; Ralf's monotonicity rule) and is what broke this area for
five years. Frontends that know tighter scopes (Julia, C++ temporaries) declare
them; objects whose address is never observed can still be narrowed freely
because nothing observes the difference.

**11. "The old bitcode upgrade sets `distinct` broadly."**
It reproduces exactly the old compiler's assumption for observations that
already exist in the bitcode; it costs reuse for observed objects in old
modules, never correctness. New frontends emit precise ranges and constraints.

**12. "`icmp` of disjoint-range objects is not folded; is that a regression?"**
It is the project rule (a comparison folds only when the ranges overlap). The
measured `7zip` fold and every comparison of simultaneously-live objects are
preserved; the disjoint-scope comparisons of `#107975` are exactly the ones
whose folding produced the unsoundness.

**13. "Compile time."**
One layout (packing over an explicit relation), one upgrade pass (legacy only),
verifier rules that are local or one reachability query per range site. Deleted:
marker matching, `GetUnderlyingObjects`, degenerate slots, IR mutation in
coloring, and the previous candidate's commit/colouring machinery.

**14. "EH, coroutines, `setjmp`, threads, sanitizers."** Covered by
`02` §2.3 and `05` §5.6/§5.7; `Π` is fixed per activation, frames are disjoint,
`returns_twice` is conservative, ranges are the sanitizer brackets.

**15. "Non-integral pointers / ptrauth / CHERI."** Out of scope; `icmp`
compares `ptrtoaddr` values; constraints are separation relations on addresses
and stay orthogonal to non-address bits.

**16. "Why is an access through the object value of a ranged object poison/UB
instead of 'allowed while some range is live'?"** Because the object value
outlives every range: it exists before the first opener and after every end, so
"allowed while some range is live" would let a pointer computed before a
refresh silently reach the new bytes — the `#230810` hole — and would leave
`ptrtoint` exposures of the object value unbound to any instance. The strict
rule is what makes freshness derivable for *all* pointers, including those that
predate the first range. The cost is bounded and mechanical: the ports that
create accesses are enumerated in `03` §3.3.8, the fallback (widen the range /
keep the implicit range) is always available, and `-verify-frame-access` audits
the pipeline output. A relaxed variant was considered and rejected as a silent
weakening of the guarantee, not as a shortcut.

**17. "F5b defers `byval`/`sret` comparison folds; is the relation lost?"** No:
the relation (different live activations, M3) is still enforced by the
placement, both before inlining (different frames are disjoint) and after (the
byval storage is live across the inlined region, so M1 separates it from every
callee object live inside). Only the *constant* is deferred to the point where
both sides are objects of one function, which is where the fold can write its
own constraint. The measured `sret` shape is not folded today either, so this is
not a regression; the complete loss list is `05` §5.7.

**18. "Old bitcode whose fold was already erased."** The upgrader cannot
recover an observation that no longer exists (`07` §7.2 step 5). It preserves
every *surviving* observation (by marking those objects `distinct`) and accepts
the residue: constants produced by the old inconsistent model had no
well-defined behavior to preserve. Marking all allocas `distinct` would be
exact but deletes all reuse for old modules; rejected.

**19. "Splits and merges make placements freer than the source; why is that
sound?"** Because they are allowed only for address-unobserved objects, and no
pass introduces a new address observation out of nothing (`04` L7; the full
argument is `02` §2.6.4). The one decomposition mechanism (`icmp` of `select`)
requires an existing comparison, which is itself an observation.

**20. "Why is `frame.separate` not a metadata fact, and why does it bind the
whole activation?"** Metadata can be dropped by passes and cannot be a *use* of
the objects, so it could neither keep the objects alive nor block split/merge
(invalidation would be silent). An instruction is verifiable, clones with its
operands, is never removed by DCE (it is an `assume`-style inaccessible-memory
write, `06` §6.3.1), and it lives in the entry block, where R-ENTRY reads it:
that is what "binding the activation" means, and there is no path on which the
declaration is conditionally active (`02` §2.2.3). A per-execution
(assume-like) reading is not viable: after a fold the constant is a free value
that later passes rematerialize and move, so "the constraint dominates every
use of the erased comparison" is untrackable — the `#169361` failure mode this
model exists to eliminate. It also is the *only* state a fold creates, so
there is nothing else to maintain.

**21. "Why not just fix `StackColoring`?"** Because the problem is not the
coloring algorithm but the absence of a normative address semantics: as long as
identity facts are derived from ad-hoc analyses, folds cannot stay justified
when liveness is recomputed (`#169361`, `#131927`), and "distinct live
allocations" remains a policy rather than a guarantee. ESC fixes the semantics
(placement, ranges, constraints) and replaces the coloring with a layout that
implements it. A better packing heuristic can still be developed and shipped
inside ESC without touching the model (`05` §5.3).

**22. "Vector pointers, atomics, threads, address spaces."** Vectors: values
work, no cross-object folds (no per-lane constraint form), so nothing can
become inconsistent (`04` F13). Atomics: the admission test is the load/store
test; atomicity is the shared model's (`02` §2.3.1). Threads: one placement per
activation, live frames of different threads are disjoint (M3); the model
imposes no cross-thread ordering (the shared model's atomics do). Address
spaces: objects and constraints live in one address space (V2); changes of
space produce foreign pointers.

## 8.2 Decisions that close the audit questions

Each of these was a candidate hole during the audit; the model now *decides* it
and the decision is part of the design, not a TODO.

1. **Constraint cleanup: none.** Constraints are permanent while their objects
   exist, and their objects cannot be deleted while a constraint names them
   (`02` §2.6.4/§2.6.5). The cost is at most one constraint per folded
   comparison; reclaiming it would require tracing erased constants, which is
   exactly the fragile bookkeeping the model rejects.
2. **`MayOverlap`: one definition.** The instruction-level may-live bit dataflow
   (`02` §2.2.2); a point where two objects' bits meet is an overlap. One linear
   pass, no per-pair products, no budgets. The relation is deliberately
   conservative (two paths may set the two bits).
3. **Inliner: fixed conservative rule.** Insert a constraint for every
   cross-frame comparison and every address-observed cloned/caller pair, unless
   `MayOverlap` already separates the pair. Precision comes from
   `captures(address)`/`nocapture` annotations, not from a runtime measurement.
   The worst case is one constraint per observed pair per call site.
4. **Shrinking: address-unobserved objects only.** No materialization variant:
   ranges are the frontend's prescription, and an observed object keeps them
   (`02` §2.6.3).
5. **No sub-extents, by design.** Object identity is atomic; smaller lifetimes
   are separate objects. An address-observed object cannot be split; this
   matches today's SROA, which already refuses to split allocas whose addresses
   are observed by `icmp`/`ptrtoint` (verified in this checkout).
6. **Same-object offset folds: offset observations.** One form for both fold
   kinds (`02` §2.2.3); no separate "offsets observed" mark.
7. **`parallel_alloca`/vectorizers: defined mapping.** Lanes are objects; a lane
   whose address must be unique is `distinct`; the anchor value is a range over
   the lane's object. No new construct is required.
8. **`#34450`-family folds: scope boundary.** The model does not fold against
   arbitrary values (F9); an unpredictable-address property belongs to the
   shared heap/pointer model and is out of scope (`04` C14).
9. **Cross-function storage sharing: scope boundary.** Inlining is the
   mechanism; non-inlined frames stay disjoint (M3), as today.
10. **Frontend migration: the model's requirement, with a fallback.** Every
    access goes through a range value (C15); objects that never declare a range
    keep the implicit range and need no change, so the port can be incremental.
11. **Formal proofs: out of scope.** The acceptance criterion is the operational
    semantics plus `llubi`'s enumerating mode (R10); Miri/Alive2 are not
    authorities.
12. **Sanitizer trap-vs-poison: unchanged shared convention.** The range regions
    are exact; whether the instrumentation traps on a dead load that the spec
    calls poison is today's documented convention (`#194940`).
13. **Object resolution: one syntactic function.** `resolve` (`02` §2.2.4) is
    the only way any rule learns which object a pointer belongs to; it is
    shallow, local and O(chain), requires unique resolution for constraint
    operands and the verifier, and lets folds handle `phi`/`select` by the
    all-arms-agree rule (`04` F12). No alias analysis is consulted.
14. **Memory effects: fixed, assume-shaped.** `frame.range`/`frame.end` are
    `IntrArgMemOnly` like today's markers; `frame.separate` is an
    `IntrWriteMem`/`IntrInaccessibleMemOnly` call (`06` §6.3.1) so DCE keeps it
    while AA sees nothing; the consumer ports are enumerated with file
    coordinates, including the `BasicAA` look-through that makes handles alias
    their object.
15. **Mixed modes are rejected.** `frame.*` on an object that still has
    lifetime markers is a verifier error (V7); `frame-upgrade` is inserted
    automatically by `opt`/`llc`/`lli` and the clang/rustc pipelines (`07`
    §7.1); legacy mode is a compatibility window with today's semantics.
16. **Range precision is the frontend's responsibility** (`06` §6.4): a
    frontend may end a range early only where the address is unobserved and
    the language imposes no distinctness; the compiler never shrinks an
    observed object for it. This is the mirror of 2.6.3.
17. **Access handles are strict and ported, not relaxed** (`03` §3.3.8): the
    object value never grants access when explicit ranges exist; the ports that
    create accesses are enumerated; `-verify-frame-access` is a best-effort
    auditor whose blind spots (provenance through memory) are stated rather
    than papered over.
18. **`frame-upgrade` freezes the old use-based reuse in ranges.** For a
    marker-free, address-unobserved alloca the upgrade emits a first-to-last-use
    range (`07` §7.2 step 8), which is what today's first-use coloring computes
    from uses. This keeps old modules' frames (measured −2.7 % object-frame vs
    today on a 646-function corpus, `05` §5.7) without reintroducing
    use-derived reuse in the semantics: after the upgrade the reuse fact is an
    explicit range, stable under every later transformation. An
    address-observed marker-free alloca keeps the implicit whole-function
    range.
19. **Resolution and use discovery are two different functions.** `resolve`
    (`02` §2.2.4) is the exact, syntactic "which object, which offset" used by
    constraints, folds, the layout and the memory-effect anchors; the *use
    closure* is a deliberately conservative "which instructions can touch this
    object" used only by transformation preconditions and access rewrites
    (through memory ⇒ unknown ⇒ precondition fails). Mixing them would either
    make the verifier need alias analysis or let a rewrite miss accesses.
20. **Coroutine-frame and sanitizer storage leave the model cleanly.** An
    object moved to the coroutine frame is heap-like: stable address,
    allocation-disjoint, range ops rebuilt or dropped, source inequalities kept
    structurally. ASan's fake stack keeps the alloca as the model object (the
    redirection is placement); no pass mints a model object from a call result.
21. **Constraints are entry-scoped declarations.** R-ENTRY reads the entry
    block's `frame.separate` instructions and filters `Π` by them
    (`02` §2.2.3); the instruction's own step is vacuous, and V1 requires the
    entry block. Binding the whole activation is the point: entry always
    executes, so the declaration is unconditional over the activation, which is
    what survives constant rematerialization and code motion. A per-execution
    reading is rejected as untrackable (`08` objection 20).

## 8.3 Comparison with the candidate designs

Five candidates were produced in the proposal phase (`work/proposals/`); ESC
supersedes the selected first-generation design (AGS) after review.

| Criterion | D1 (slots+tags) | D2 (pin) | D3 (markers) | D4 (layout) | D5/AGS (groups) | **ESC** |
| --- | --- | --- | --- | --- | --- | --- |
| one live range per value (C15) | yes | yes | **no** | yes | yes | yes |
| folds read/write | tags added by folds | pin added by folds | tags | committed placement | committed partition | **constraint added by the fold** |
| commitment machinery | CoLive + CMR | pin lifecycle | T6 | cells + placement immutability | commit pass + colouring policies | **one instruction** |
| reuse | exact `CoLive` | colouring | exact `C` | committed | partition | layout over `MayOverlap` |
| fold stability | CMR obligation | pin | T6 obligation | placement immutability | never-merge groups | **monotone constraints, nothing to maintain** |
| frontend burden | new value model | new free op | none | none | groups exposed | **scopes only** |
| IR delta | medium | small | smallest | large | large | small |

ESC keeps what the other candidates got right — the object/range split (C15),
fresh values per range, no zapping, one placement per execution — and replaces
the commitment machinery they each invented with the one fact a fold actually
needs, written where the fold happens.

## 8.4 Deliberate scope and quality decisions

These are choices, not holes: each is either required by the project's scope or
is a sound pessimization with a stated bound.

1. **Pass disciplines are pass obligations** (fold ⇒ constraint; shrink
   condition 2; inliner insertion). All are local and instrumented by the debug
   checkers (`03` §3.5); they are the price of not being verifier-checkable
   after the fact (their operands are erased).
2. **Constraints are permanent**; the cost is one constraint per folded
   comparison, never reclaimed. Accepted: tracking would reintroduce
   erased-constant bookkeeping.
3. **The inliner is conservative for address-observed, disjoint-range pairs.**
   Bounded by observed pairs per call site; `captures(address)` narrows it.
4. **Frontends own their range precision.** The model does not shrink declared
   ranges of observed objects; objects with no ranges keep the implicit
   whole-range behavior (with the `frame-upgrade` step-8 synthesis for the
   address-unobserved ones, so marker-free IR keeps its frame size).
5. **`MayOverlap` is conservative** (may-live dataflow): some pairs that are
   never dynamically co-live are still separated, costing stack, never
   correctness.
6. **No sub-extents and no cross-function sharing** (scope); no `#34450` folds
   (shared model); no formal proof obligation (llubi is the acceptance).

Correctness rests on M1/M2 of the final placements plus the three pass
disciplines; the independent audits found no remaining hole in the placement
rules.
