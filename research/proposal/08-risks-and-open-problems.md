# 08 — Risks, Objections, Open Problems

## 8.1 Objections and rebuttals

**1. "Folds still create state; that is the tag proposal (P4) over again."**
Yes — deliberately, and per pair. The dossier's P4 problems were about a
*global* tag: inlining multiplicity, coarse over-separation, tags lost with
marker pairs, "the fold is not a pure simplification". ESC's constraint is
per pair, clones with its operands, is never removed by simplification, is
position-irrelevant, and is written exactly when the fold happens. The previous
design avoided fold-created state by building a commit pass, a partition, a
fold-relevance gate and a colouring policy; from the frontend's point of view
that machinery serves no language rule. One explicit instruction per folded
comparison is the smaller commitment.

**2. "Folds that need a constraint are not pure simplifications."**
They are refinements: adding a constraint removes placements, and the constant
is true under all remaining ones. Read-only analyses do not do them; mutating
folds do, and that is honest: the fold *is* a layout commitment.

**3. "Residual waste: a constraint whose folded value later dies."**
At most one unreclaimed slot per such fold. It is the price of never having to
maintain a partition; reclaiming it needs a "no surviving observation" proof
(open problem 1). Compare the alternatives: not folding (loses the measured
`7zip` optimization), or a commit pass with its own policies and failure modes.

**4. "The inliner's constraint insertion is conservative."**
It bites only address-observed, disjoint-range pairs; `captures(address)` and
`nocapture` refine it over time. The fallback (insert a constraint) is always
correct and pessimizes only stack. Measured on a minimal shape (four captured
1 KiB locals inlined once) the frame doubles; the large-scale cost is an open
measurement. Cross-call reuse of unobserved objects is unaffected.

**5. "Shrinking is now constrained; does that block DSE-style narrowing?"**
Condition 2 of 2.6.3 blocks shrinking an **address-observed** object unless the
pass materializes the separations that surviving observations rely on. For
unobserved objects nothing changed (the no-access proof suffices). Address-
observed objects are exactly the ones whose lifetime carries the language's
inequality guarantee, so this is the prescriptive position, not a defect. An
instrumented checker (`-verify-frame-shrink`) makes violations visible.

**5b. "Observedness appears in split/merge and shrink preconditions, and
observation is erased by folds."**
Fixed by construction: a `frame.separate` constraint *is* an operand use of
both objects, so it keeps them "observed" for the preconditions even after the
comparison folded. The same-object offset fold writes its own offset
observation for exactly this reason, and a shrink that removes an overlap must
either find the object unobserved or materialize the separations. Observedness
remains a *rewrite precondition*, never a semantic property.

**5. "Observedness appears in split/merge preconditions, and observation is
erased by folds."**
Fixed by construction: a `frame.separate` constraint *is* an operand use of
both objects, so it keeps them "observed" for the precondition even after the
comparison folded. The same-object offset fold (F2) writes its own constraint
for exactly this reason. Observedness remains a *rewrite precondition*, never a
semantic property.

**6. "No sub-extents means SROA loses field-level reuse."**
Address-unobserved objects can still be split into separate objects (the common
SROA case); address-observed objects keep their identity, so a dead field's
bytes inside a live struct are not reused. Frontends can split objects they
control. If measurement shows a real cost, sub-extent ranges are a compatible
extension (`08` §8.2).

**7. "The verifier cannot check the fold⇒constraint discipline."**
Correct, and it is the one core pass obligation. It is local to the fold helper
and testable per fold site; the instrumented checker `-verify-frame-folds`
records each fold and verifies that its constraint exists at the end (a
post-hoc scan of constants is impossible — their operands are gone). The status
quo has no such discipline at all.

**7b. "One constraint per compared pair may be numerous (the inliner's O(N·M).)"**
Constraints are tiny, position-irrelevant instructions, deduplicated per pair;
the inliner's insertion is bounded by the compared/captured pairs at the call
site. Precision (`captures(address)`) and a budget are open measurements.

**8. "Ranges are prescriptive, so the compiler cannot improve a too-wide
frontend declaration."**
That is the point: shrinking a declared range changes observable address
relations (`#132085`; Ralf's monotonicity rule) and is what broke this area for
five years. Frontends that know tighter scopes (Julia, C++ temporaries) declare
them; objects whose address is never observed can still be narrowed freely
because nothing observes the difference.

**9. "The old bitcode upgrade sets `distinct` broadly."**
It reproduces exactly the old compiler's assumption for observations that
already exist in the bitcode; it costs reuse for observed objects in old
modules, never correctness. New frontends emit precise ranges and constraints.

**10. "`icmp` of disjoint-range objects is not folded; is that a regression?"**
It is the project rule (a comparison folds only when the ranges overlap). The
measured `7zip` fold and every comparison of simultaneously-live objects are
preserved; the disjoint-scope comparisons of `#107975` are exactly the ones
whose folding produced the unsoundness.

**11. "Compile time."**
One layout (packing over an explicit relation), one upgrade pass (legacy only),
verifier rules that are local or one reachability query per range site. Deleted:
marker matching, `GetUnderlyingObjects`, degenerate slots, IR mutation in
coloring, and the previous candidate's commit/colouring machinery.

**12. "EH, coroutines, `setjmp`, threads, sanitizers."** Covered by
`02` §2.3 and `05` §5.6/§5.7; `Π` is fixed per activation, frames are disjoint,
`returns_twice` is conservative, ranges are the sanitizer brackets.

**13. "Non-integral pointers / ptrauth / CHERI."** Out of scope; `icmp`
compares `ptrtoaddr` values; constraints are separation relations on addresses
and stay orthogonal to non-address bits.

## 8.2 Open problems

1. **Constraint cleanup.** Removing `frame.separate(a,b)` when no surviving use
   can observe the pair (the folded value died and there is no other
   observation) would reclaim the residual waste. It needs an exact
   "observation" analysis; it must never be required for soundness.
2. **`MayOverlap` cost.** The exact form is the per-object subset automaton
   (1–3 sites); the block may-live dataflow is the cheap sound form. Budgets and
   algorithms for very large functions are unmeasured; the layout, inliner and
   certificate must share one choice.
3. **Inliner precision.** The conservative capture rule measured 2× frame on a
   minimal four-1KiB-locals shape; how much `captures(address)` recovers on real
   code is unmeasured.
4. **Shrink materialization policy.** When an address-observed object's range is
   shrunk, the pass may either decline (default) or materialize the lost
   separations as constraints; which passes should do the latter needs
   measurement (the instrumented checker exists).
5. **No sub-extents.** SROA field-level splitting of address-observed objects is
   lost; if it matters, sub-extent ranges (`frame.range(%o, off, size)` with the
   intra-object concurrency rules) are the extension, at the cost of verifier
   and layout complexity.
6. **Same-object offset folds (F2).** They insert an offset observation between
   two GEPs; a dedicated "offsets observed" mark may be preferable if it shows
   up in profiles.
7. **`parallel_alloca` and vectorizers.** Per-lane identity as separate objects
   or `distinct`; the canonical lowering needs a worked design once the RFC
   settles.
8. **`#34450`-family folds.** Not covered; a shared-model
   `address_unpredictable` property is the only sound route, and it is
   heap-model work.
9. **Cross-function constraints.** An interprocedural version could share
   storage across calls when objects are known dead at each other's live points;
   today only the inliner does this, per call site.
10. **Frontend range precision and the addressing refactor.** The first-use-off
    cost was re-measured at +0.13 %/+0.39 % on different TU sets (this proposal
    initially reported +0.71 %). The bigger question is the addressing-layer
    migration cost (every access through a range value); an incremental
    migration path (implicit ranges) exists but the full port is unmeasured.
11. **Formal proofs.** Refinement lemmas of `02` §2.6 are hand proofs; llubi's
    enumerating mode is the executable check. Miri/Alive2 are not authorities.
12. **Sanitizer trap-vs-poison.** `#194940`'s convention remains: a trap on a
    dead load is stricter than the poison rule when the value is unused.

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

## 8.4 Residual risks, ranked

1. **Pass disciplines not verifier-checked** (fold ⇒ constraint; shrink
   condition 2; inliner insertion) — all are local and instrumented by the
   debug checkers (`03` §3.5), but they remain pass obligations.
2. **Residual constraint waste** (bounded, reclaimable in future work).
3. **Inliner conservatism** for observed, disjoint pairs (measured 2× on a
   minimal shape; large-scale cost unmeasured).
4. **Frontend addressing-layer migration and range precision** (quality;
   frontends own it; implied ranges are the fallback).
5. **`MayOverlap` cost** and the shared-approximation requirement (cheap sound
   form always available).
6. **Shrink materialization policy** (decline vs materialize for observed
   objects) needs a measurement-driven default.

The model's correctness rests on M1/M2 of the final placements plus the three
disciplines above; no known hole remains in the placement rules themselves after
the independent audits.
