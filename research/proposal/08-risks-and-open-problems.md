# 08 — Risks, Objections, Open Problems

## 8.1 Objections and rebuttals

**1. "This is just D2/D4/D5 in disguise; nothing is genuinely new."**
The individual ingredients are old; the combination is not: (a) a *group
partition* is the only committed address fact, and it is one-way (folds read,
never write); (b) *live ranges are access values*, so freshness is SSA-level;
(c) *reuse is the layout* over an exact relation, with no shrinking. The
decisive property, which no prior proposal has, is that **no optimization
creates or consumes an address fact**: every fold is a pure read of the
partition, and the partition is monotone. This is what makes `#131927` and
`#169361` structurally impossible rather than pass-discipline-dependent.

**2. "A fold that reads a committed partition is fine, but who commits?"**
`frame-commit`, an idempotent early pass whose default policy is "materialize
the **fold-relevant** conflicts (a pair that `MayCollide` and that a live
comparison compares) in different groups; leave a conflicting pair that no
comparison uses uncommitted (M1 protects it while the overlap lasts, and the
storage comes back once the overlap is gone); never merge two existing groups;
split groups or colour new objects when needed". Frontends may pre-assign
groups. If the commit never runs, the model is still sound (no alloca-alloca
folds, maximal freedom, layout separates M1 pairs). So the commit is a pure
optimization pass and its absence degrades quality, never soundness.

**3. "Committing early fossilizes reuse."**
The partition is computed with the exact `MayCollide` (not intervals, not first
use) and is *refinable*: new objects get groups later, and a group may be split.
The only thing that cannot happen is re-merging a split, and a split happens
only when a new separation is required (a new `MayCollide`, or a frontend/opt-in
separation), in which case re-merging would be unsound anyway. The measured
`foo` example is equal (8192 vs today's 8200), and the `#143800` prototype's
numbers are the bar.

**4. "Requiring accesses to use range values is a huge pass sweep."**
Three mitigations: (a) an object with no ranges keeps its own value as the
access handle, so marker-free/legacy IR needs *no* rewriting; (b) the upgrade
rewrites uses once, with a conservative fallback; (c) the rules are provenance
rules, not syntactic ones: a range-derived pointer that travels through memory
or a call keeps its provenance, so passes that move pointers around (GVN,
LSR, loop transforms) do not need to be taught anything new — only passes that
*synthesize* accesses from object values (rare; SROA/mem2reg delete accesses)
must use the range value.

**5. "Uncommitted objects may co-locate with anything: does that not reintroduce
the bug?"**
No: (a) no fold reads uncommitted objects (F5); (b) every observation reads the
same placement `Π`; (c) M1 still forbids co-locating may-colliding ranges. The
uncommitted state is exactly today's `unnamed_addr`-style "may or may not be
equal, consistently", made coherent by the single placement.

**6. "The inliner rule (2.6.7) will cost stack."**
It bites only for *address-observed* callee objects merged into
*address-observed* caller groups. Objects that may be live together are already
separated by M1; the rule concerns disjoint-range observed objects. The
fallback (fresh group) is free of correctness risk; `captures(address)`
annotations recover precision as frontends add them. This is strictly more
permissive than a model that would forbid cross-frame merging altogether.

**7. "You lose the `foldAllocaCmp` optimization."**
Yes, deliberately. It is the `#34450`/`rust#130388` unsoundness: a per-comparison
choice cannot satisfy a program that enumerates addresses. The reproducer no
longer fires in this checkout for unrelated reasons, so the measured cost so
far is zero; if it ever matters, the honest fix is a shared-model
`address_unpredictable` property, not a syntactic proxy.

**8. "The verifier cannot check M1/M2 statically."**
Correct, and by design: placement is a code-generation artifact, not IR text.
The certificate (`-verify-frame-layout`) recomputes the relation from the final
IR and checks the emitted frame, in the same way `-verify-machineinstrs` checks
codegen. The always-on verifier checks the *lifetime structure* (V1–V5), which is
what the "no use-walking" requirement is about.

**9. "Passes that shrink/split can still break things."**
Those are the only pass obligations, and all are pessimization-only: the safe
fallback (widen, keep the object, use sub-extents) is always available, and the
dangerous direction is detected by the debug checkers (`-verify-range-conservation`,
`-verify-frame-folds`, `-verify-frame-groups`). Compare the status quo, where
`StackColoring` shrinks by default and nothing detects it.

**10. "Compile time."**
One commit (one `MayCollide` + greedy), one layout (packing), one upgrade pass
(legacy only), verifier rules that are local or single reachability queries. The
deleted work: marker matching, `GetUnderlyingObjects`, the degenerate-slot
logic, IR rewriting in `StackColoring`, and the family of pass special cases for
markers.

**11. "EH/`setjmp`/threads."** R-CALL/R-UNWIND/R-SUSPEND/R-LONGJMP cover them;
the `setjmp` rule is conservative but rare, and `Π` fixed per activation makes
`longjmp` see the same addresses (the `#196542` bug shape is impossible).

**12. "Sanitizers trap where the spec says poison."** Unchanged convention
(`#194940`); AGS gives the sanitizer exact, direct regions to instrument.

**13. "Dynamic allocas are left inconsistent."** They keep today's semantics
exactly (`04` C8); AGS adds the frame-disjointness axiom (M3) and stops folding
comparisons that involve them (F9). The `stacksave`/`stackrestore` hole
acknowledged in the 2013 `haveNonOverlappingStorage` comment becomes a rule.

**14. "Non-integral pointers/ptrauth/CHERI."** Out of scope; `icmp` compares
`ptrtoaddr` values, and groups are a separation relation on address bits, which
is orthogonal to non-address bits. Relational folds are not performed across
groups, so no order facts leak into capability machines.

**15. "The model changes `alloca` (new operand) and adds intrinsics."** True;
the alternative (reusing `lifetime` with changed semantics) has failed for five
years because the marker surface is movable, deletable and unfindable. The new
names also make the upgrade safe (no signature churn).

## 8.2 Open problems (deliberately not resolved here)

1. **Exact `MayCollide` cost and budget.** The exact pairwise product check is
   `O(V+E)` per byte-overlapping range-site pair. Real functions may have many
   co-grouped candidate pairs; the cheap over-approximation is always available
   (sound, less reuse). A budget/rejection rule (producer must split the group)
   or a better algorithm (product automata for all pairs at once) is needed;
   the prototype measurement is the arbiter.
2. **Commit policy tuning.** The default gate is "live and foldable
   comparison"; a cost model (object size, comparison weight, hotness) could
   tighten or loosen it, and the choice among compatible groups for a
   conflict-involved object is a pure colouring-quality parameter. A **fold
   ledger** — reference-counting the separation on the folded constant, so the
   pair can be re-merged when the constant dies and no surviving observation
   connects them — is the conceivable way to reclaim the residual waste
   (`05` §5.3) without reintroducing a fold-created *precondition*; it must
   never be required for soundness. Needs measurement before anyone writes it.
   The model is policy-agnostic.
3. **Independent splits for observed objects.** AGS forbids them unless the
   object is unobserved. A finer condition ("the surviving observations cannot
   distinguish the pieces") would recover some SROA cases; it needs an
   observation analysis. The deferred F2 fold keeps the door open (the
   observation is still in the IR when the split runs).
4. **Same-object offset folds.** Currently deferred to late passes. If
   measurement shows a middle-end loss, the alternative is a monotone
   "offsets-observed" mark on the object set by the folding pass (blocking
   independent splits); this is designed but not adopted.
5. **`parallel_alloca` and vectorized locals.** One instruction, many
   activations; AGS expresses per-lane identity as separate objects or groups,
   but the canonical lowering and its verifier rules need a worked design once
   the RFC settles.
6. **`#34450`-family folds.** Not covered; a shared-model
   `address_unpredictable` property (or a module-level "avoid constant
   addresses" rule) is the only sound route, and it is heap-model work.
7. **Cross-function groups.** Whether objects of a caller and a callee could
   share storage when known dead at each other's live points (an interprocedural
   partition). Today's model does not attempt it; the inliner's injective
   remapping is the only cross-frame mechanism.
8. **Exactness of the cheap `MayCollide`.** The candidate filter (may-live
   sets) should be proven sound (it is: disjoint may-live sets at every block
   imply no simultaneous liveness) and its precision measured.
9. **Verifier integration.** `frame-commit` is expected early; its interaction
   with LTO/ThinLTO pipelines, `-O0`, JIT and the new pass manager needs a
   scheduling design (the model only requires "before folds and before the
   layout").
10. **Formal proofs.** The refinement lemmas of `02` §2.6 are hand proofs; a
    machine-checked version (llubi enumerating mode over the catalogue, or a
    small Coq/Alive2-style model) is future work. Miri/Alive2 are not
    authorities; llubi is.
11. **`structured.alloca` interior access.** Groups/ranges work at the base;
    interior pointers remain target-layout-dependent. Whether the layout engine
    can honor groups for interior subobjects is unverified.
12. **`returns_twice` precision.** The conservative rule treats all ranges
    opened before the call site as may-live there; a finer model is possible but
    not needed for soundness.

## 8.3 Comparison with the other four candidates (why AGS)

The complete proposals are preserved under `work/proposals/` (not part of the
durable deliverable). Summary of the decision:

| Criterion | D1 | D2 | D3 | D4 | AGS |
| --- | --- | --- | --- | --- | --- |
| One live range per SSA value (C15) | yes | yes (per site) | **no** (epochs) | yes | yes |
| Folds create IR state? | yes (tags) | yes (pins) | yes (tags) | no | **no** |
| Fold premise robustness | CMR (pass obligation) | pin monotone (obligation) | T6 (obligation) | placement immutability (obligation) | group monotonicity (structural) |
| Verifier well-formedness | PSD + shapes | V1–V7 | V1–V4 only | V1–V8 | V1–V5 + certificate |
| Reuse reliability | exact `CoLive` | interference colouring | exact `C` | committed layout | partition + `MayCollide` |
| Address stability across ranges | yes | **no** | yes | yes | yes |
| IR change | medium | small | smallest | large | medium |
| Upgrade cost | use rewriting | trivial | none (flag) | one pass | use rewriting with fallback |
| Measured cost evidence | 8200-byte anchor | projections | +0.71 % (21 TUs) | equal on anchors | 8192 anchor + commit |

The two strongest alternatives were D2 (smallest change, best compatibility) and
D4 (committed layout). D2 was rejected because its fold mechanism ("fold ⇒ add a
pin") is the very shape `#131927`/`#169361` attacks (the pin is a
fold-created fact), and because it loses address stability across a local's live
periods. D4 was rejected because committing *placements* (cells/offsets)
commits more than folds need, creates a "placement never changes / same-placement
replacement" discipline for every later pass, and is less aligned with the
shared heap model. D3 violates the project's C15 premise. D1's fold-tag
mechanism reduces to a pass obligation (CMR), and AGS strictly dominates it on
the stability axis while keeping its operational clarity.

## 8.4 Residual risks, ranked

1. **Commit policy quality** (stack size on real code). Mitigation: prototype
   and measure; the safe fallback (merge everything but M1) is always available.
2. **Pass sweep for accesses** (implementation cost). Mitigation: implicit
   ranges keep legacy code unchanged; the fallback is always the whole-function
   range.
3. **`MayCollide` cost** on very large functions. Mitigation: cheap
   over-approximation; budget; splitting groups.
4. **Debug checkers not enforced in production.** Mitigation: the checkers are
   cheap and run in bots; the dangerous obligations are pessimization-only.
5. **Frontend conservatism** (`captures(address)` defaults) costing stack.
   Mitigation: annotations; the loss is bounded by address-observed disjoint
   objects.

None of these is a soundness risk; the model's correctness does not depend on
any optimizer getting an analysis right — only on the layout obeying M1/M2,
which is checked.
