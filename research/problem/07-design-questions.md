# 07 — Candidate-Model Design Questions

Every candidate model for the new representation must take a position on the
questions below; together they form the comparison grid. They are not pending
decisions: uniform, cross-model constraints and decisions live in
`04-constraints-and-requirements.md` and `AGENTS.md`, and candidates are
judged by how they answer these questions within those bounds.

Cross-model decisions taken so far (candidates must be consistent with them):

- **Scope**: only alloca/lifetime-specific problems. Anything that applies
  equally to heap allocations (general pointer/provenance rules, `ptrtoint`/
  `inttoptr`, non-integral pointers) follows the shared model and is out of
  scope. Once allocated, a stack object is indistinguishable from a heap
  object (`04` C14).
- **Identity and liveness**: each live range is a fresh SSA value with fresh
  provenance; there is no alloca with several live ranges (`04` C15).
- **No zapping**: the end of a live range invalidates access only; address
  computation on the dead value stays defined (`04` C6).
- **Dynamic allocas**: non-entry allocas, VLAs and `stacksave`/`stackrestore`
  keep their current semantics; the new model must not contradict them
  (`04` C8).
- **Coroutines required, `setjmp` conservative** (`04` C9).
- **New allocation constructs** (`structured.alloca`, `parallel_alloca`, MLIR
  `alloca_scope`) must coexist under defined interaction rules (`04` C12).

## Q1. What is the identity of a stack allocation?

Options that appear in the record:

- **Per `alloca` instruction** (instruction identity; today's de-facto model
  for folding, and Alive2's block ids which are fixed at definition).
  Problem: inlining clones/merges instructions and creates multiple dynamic
  "variables" per instruction (efriedma's requirement; #132085); an
  instruction can appear in a loop, so "identity per instruction" conflates
  iterations.
- **Per dynamic activation** (like `malloc`): each execution of the alloca
  creates a new object. Problem: the entry-block convention means the
  instruction executes once; also cloning/merging changes the number of
  activations (efriedma in t/90106: "instructions don't have identity: they
  can be cloned/merged/etc.").
- **Per live period** (Miri's model: `StorageLive` creates a fresh object;
  each live period is a new allocation with a possibly different address).
  Rust formalized this in the 2024 FCP on rust#99160: `StorageLive` on a live
  local "implicitly free[s] and then re-allocate[s]" the local, "potentially
  giving it a new address and resetting its contents to be uninitialized";
  existing pointers to the old storage are invalidated. Problem for LLVM: the
  address must remain stable for hoisted address computations (coroutines
  require it: Chuanqi Xu, t/78451); LangRef currently says a second
  `lifetime.start` "does not change the address of the object".
- **Per declaration/scope** (frontend-level identity: distinct source
  variables are distinct objects while both are in scope). This is what C/C++
  and Rust promise (UCG#206), but it is not representable when the source-level
  variables have been lowered to one alloca (inlining) or one source variable
  to many allocas (SROA).

Fundamental tension: identity must be a stepwise/syntactic property (C1) but
must also survive cloning/merging and match the language-level notion of
"object".

Project premise: identity is per live range, and each live range is a fresh
SSA value with fresh provenance; the remaining design work is how the value is
introduced and how frontends map their scopes onto ranges.

## Q2. When must two allocations have distinct addresses, and when may they
share?

The positions:

- **C/C++/Rust requirement**: distinct *live/overlapping-lifetime* objects must
  compare unequal (C11 6.5.9p7, C++ [expr.eq], UCG#206; Alive2 implements it).
- **nikic's counter-position** (#132085): "I don't believe that overlapping
  lifetimes are intended to guarantee that the addresses differ. They should
  be consistently observed as equal or not equal at runtime, but I believe both
  outcomes are legal. (Similar to how e.g. two different functions may or may
  not compare equal.)" This position has no operational model for inlining
  (tmiasko: a function without markers must keep its behavior after inlining,
  where lifetimes suddenly overlap). Later in the same thread nikic concedes:
  "Anyway, my assumption about how this is supposed to work is probably wrong.
  In any case, we should explicitly document the semantics in LangRef." —
  i.e. neither position claims the status quo is adequately specified.
- **tmiasko's requirement**: "the entire purpose of lifetime intrinsics is for
  them to be sufficient for merging stack slots, it must be possible to observe
  distinct allocas having the same address, and LangRef needs clarification"
  (for non-overlapping) and "if any, the issue is explaining why it is
  possible to observe distinct allocas having the same address" (for
  overlapping).
- **Ralf Jung**: identity must be tied to "some clear property of the program.
  Maybe it's not lifetime intrinsics, but then what is it? The answer cannot
  be 'look at how the variables are used' because there are optimizations that
  change how the variables are used" (#132085 comment).
- The **zero-size** exception is the only explicit rule ("may not be unique"),
  and the **`unnamed_addr`** one-way merging rule is the only working analogue
  of "may or may not be equal, but consistently".

Sub-questions: Are addresses adjacent in some order? (Needed for
`getelementptr` arithmetic comparisons and for the C11 one-past-the-end rule
that #13879/#52570 show is observable.) May the same object have different
addresses at different times (StorageRefresh)? Under the project premise
there is one fresh value per live range, so this concerns distinct values
rather than one object; a live range that spans a suspend point must keep its
address (coroutines).

## Q3. What exactly is "live" / "in lifetime", and who may change it?

- The markers are the only nominally authoritative source, but the backend
  starts live ranges at first use (`lifetime-start-on-first-use`, on by
  default) and treats the markers as upper bounds.
- The middle end treats `lifetime.end` as a store-killer (DSE) and
  `lifetime.start` as both a load-poisoner and store-killer, while also
  *extending* lifetimes to optimize (MemCpyOpt).
- jdoerfert's model (t/57244): lifetimes are derived/modifiable ("might become
  smaller … might become larger").
- Ralf's model: prescriptive, so shrinking overlaps must not be possible.
- `#132085` proves the shrinking behavior yields wrong addresses for
  overlapping markers; `#131927` proves the reverse transform is observable;
  `#169361` proves the whole notion is time-travel-sensitive (a never-executed
  path changes the answer).
- Marker *multiplicity* is what the backend actually reads: one pair per slot
  enables first-use narrowing; more than one pair switches the slot to the
  conservative marker-based regime (`StackColoring.cpp`, "degenerate slots").
  Inlining itself produces multiplicity (one start, one end per exit path),
  and InstCombine freely deletes empty pairs, so "how many markers a slot
  has" is not a stable
  property of the program either.
- Outside the marker world, "live" is also undefined for dynamic allocas:
  `stacksave`/`stackrestore` lets two marker-free allocas occupy the same
  address while the fold treats them as unequal, so any liveness criterion
  based on markers alone is incomplete.
- The strongest constraint on changes: Ralf Jung's monotonicity rule
  (llvm-dev 2021, quoted in `04` C2) — a lifetime change is illegal if it adds
  new observable behavior, e.g. shrinking two overlapping lifetimes (which
  would make previously-definitely-unequal addresses potentially equal). This
  directly forbids the default StackColoring behavior in #132085.

Sub-questions: is the live set a dynamic property per program point (a "region
analysis") or a static property of markers? Can the optimizer choose the live
set freely subject to interference constraints? Must the choice be committed
once made (cf. Q5)?

## Q4. What is the semantics of accesses at/around the boundary?

- Loads from dead stack objects: `poison` (LangRef since #157852); but
  sanitizers trap, and GVN/PRE can turn poison into a real load
  (#194940/#132952). Is "poison" the intended semantics for *all* accesses
  that are moved out of a live region, or only for loads that were already
  there?
- Stores: UB (LangRef). But LICM scalar promotion violates it today
  (#51838); must the representation make promotion checks impossible to
  forget?
- `getelementptr`/`ptrtoint`/`icmp` on dead storage: "return a valid result"
  (Object Lifetime). Does "valid" mean "a definite value" (which conflicts
  with reuse) or "some valid value, non-deterministic" (which conflicts with
  iteration/repeated evaluation of the same pointer)? Repeated evaluation of
  `icmp` on the same *values* is currently assumed deterministic (and
  `freeze` is the documented way to make a non-deterministic value stable),
  but the miscompilations are exactly repeated-evaluation inconsistencies.
- Pointer values after death: zap (C-style) or persist (Rust)? (Q6)
- What do *repeated/nested* starts mean? LangRef says a second start resets
  the contents and (for a dead object) reuses the address, but it defines no
  reference counting and no nesting. Discourse t/88931 shows a real producer
  emitting nested starts for one alloca after optimization; the accepted
  reading is that the first `end` takes effect and the later access is UB,
  and the verifier accepts the IR. A design that wants nested scopes needs an
  explicit operation (a fresh token/regime), not repeated markers.

## Q5. Must the compiler commit to its non-deterministic choices?

Ralf's criterion (t/57244): folding implies committing; "the compiler must
stick to that choice". The counterexamples where LLVM does not:
jdoerfert's outlining example, Ralf's dead-branch example in rust#107975,
`foldAllocaCmp`'s loop use (#34450), and the malloc address guessing
inconsistency (#54002). Current status of the examples: #34450's reproducer
is accidentally fixed (unrelated loop analysis), #54002's contradiction is
not constructible because the fold requires the other observer to be a
non-capture, but the commitment criterion itself is
still not enforced anywhere; the #169361 pattern (a never-executed path
changing the address relation) remains live. The mechanism for committing
is unspecified: a
layout decision? an attribute? a global analysis?

Related: is there a difference between "the program's behavior is
non-deterministic" (frontend semantics) and "LLVM may pick different outcomes
for two syntactic occurrences of the same operation" (optimizer behavior)?
The current model allows the latter, which no participant defends.

## Q6. Pointer zapping (decided: absent)

- Pro (C/C++ model, jyknight): deallocation invalidates pointers; enables
  coalescing with escaped addresses and arbitrary comparison results.
- Con (Rust, Ralf): "would render safe Rust unsafe"; must be opt-in from the
  frontend.
- Con (LLVM optimization, jdoerfert): "it makes our LICM and inliner wrong" if
  hoisting address computations across markers becomes invalid.
- Current LangRef explicitly keeps `icmp`/`ptrtoint` valid on dead objects,
  i.e. LLVM does *not* zap.
- The C++ standards direction (CWG 2822, accepted 2024; P2414R10/P3347R4/
  P3790R1) replaced "any other use of an invalid pointer has
  implementation-defined behavior" with a *contextual-validity* rule, and
  defines invalid-pointer loads as materializing the pointer's value
  representation ("prospective pointer values") for atomics/volatile, with a
  hashable `ptr_bits<T>` proposal whose hash is consistent with `<=>`. C23
  moved the other way: using a pointer after the object's lifetime ends is
  explicitly UB (6.2.4p2, Annex J.2). WG14 TS 6010 proposes a storage-instance
  `kill` model whose normative text requires equality operands to be valid
  while its model annex permits liveness-independent equality — an internal
  contradiction (see the language digest). So even the standards do not have
  a settled answer; both directions exist in current drafts.
- `#230810` (llubi) revives the question operationally: "Do we allow exposing
  the provenance of a dead object? … when a stack object is exposed and
  lifetime.start renews it, can we still access it via inttoptr?" dtcxzyw's
  proposed answer: invalidate provenance per live region (fresh tag), which
  breaks SSA for hoisted GEPs unless the renewal is explicit in the IR.

Consequence of "no zapping": the frontend cannot express "this escaped
address may change" as an address-level fact; such cases (C's two-scope
example, Rust's StorageRefresh, C++ temporaries whose lifetime ends) must be
handled by the range/value model instead.

The project treats the per-instruction pointer/provenance rules as settled
(implemented in `llubi`, `02` §2.5); what the model must specify is their
closure over alloca live ranges — invalidation at the end of a range,
introduction of a new range's value, and behavior under address reuse.
`llubi`'s inability to judge such programs is a downstream TODO (`#230810`),
not a blocker.

**Decided (project): no address-level zapping.** The end of a live range
invalidates access only; address computation on the dead value stays defined
under the shared rules, and no opt-in zap mechanism is required.

## Q7. How can the frontend say "these allocations must not be coalesced"?

- jdoerfert's escape prerequisite (fold only unobserved addresses) does not
  give the frontend a way to force non-coalescing.
- t/79212 (2024): a downstream user marks all allocas live for the whole
  function and is defeated by first-use narrowing; "no mechanism to express
  'must not overlap' except by making lifetimes overlap" — and that is exactly
  the case the backend ignores.
- tmiasko's marker insertion proposal (#45725 comment 36) makes InstCombine
  *add* guarantees; it depends on empty-pair removal being fixed (#131927) and
  on the producers honoring inserted markers.
- nikic's/Ralender's "distinct address tag" is the direct answer for allocas;
  the `unnamed_addr` one-way rule is the model.

## Q8. What is the right representation for "one source variable, many
allocation sites" (and vice versa)?

Inlining: one alloca, many logical variables/lifetimes (efriedma; #132085).
SROA: one alloca, many pieces (with lifetimes per piece).
`parallel_alloca`/vectorization: one instruction, many activations
(t/90106).
C++ temporaries: many allocas for one expression's temporaries (#43598).
The current model uses one syntactic alloca plus multiple marker pairs, which
StackColoring degrades to "degenerate/conservative" (rust#61849 comment).
Any replacement must have a story for this mapping (efriedma's "properly
nested" restriction is one; token/anchor values are another).

## Q9. What must the verifier check, and can it be cheap?

Candidate properties on the table: operand shape (adopted in #149310);
dominance (Kruse); joint post-dominance (Berlin); every path to `end` passes a
`start` (Kruse); balanced/nested regions (nikic/dtcxzyw); "no marker on a
value that is not a single alloca" (adopted); "markers not predicated on
runtime control flow"— which would forbid `goto` patterns that C requires
(#28641). Also: must passes that cannot maintain the property drop the markers
(and is that always sound)? Is a verifier error the right reaction to IR
produced by earlier passes (#167733, #151785), or should the passes be
required to preserve the invariants?
Two new data points: clang already suppresses markers for `goto`-bypassed
declarations (PR28267) instead of emitting unbalanced regions, and a
downstream producer was surprised by nested starts that the verifier accepts
(t/88931). If a property is to be enforced, it must first be *producible*:
neither frontends (goto, nested scopes) nor optimizations (empty-pair
removal) can currently guarantee a nontrivial invariant.

## Q10. How does the model interact with EH, unwinding, and `setjmp`?

Open since t/40133 (2016) and listed as "needs annotation" by efriedma (2023):
what happens to lifetimes on exceptional exits; where do `lifetime.end`
markers go when the cleanup path is shared; what are the rules for landing
pads, `cleanupret`, `resume`; how do `returns_twice` call sites interact
(#196468/#196542); does the static frame model still hold with
`__CxxFrameHandler`-style cleanup? No participant has produced a design.

## Q11. Non-alloca memory (decided: out of scope)

- jdoerfert/Enzyme wanted lifetime on `malloc` (dropped in #149310; Enzyme
  vendored its own `llvm.enzyme.lifetime_start/end`).
- LangRef had documented heap lifetime semantics that "LLVM's code doesn't
  support … Someone demanded that text, but I don't think anything was ever
  implemented" (nlopes, t/72697); #149310 removed it.
- efriedma's `lifetime.new`/`lifetime.delete` (placement-new-like) and
  `llvm.write.undef` (for non-stack memory) were sketched during #149310
  review; nikic preferred `memset(undef)` lowered by the backend.
- The 2026 Allocator Provenance Model handles heap provenance/address
  identity; it explicitly mentions allocas as objects that allocations can
  overlap with, so the two designs will have to agree.
- `structured.alloca` (#186811) allows lifetime intrinsics; `parallel_alloca`
  deliberately does not.

**Project decision: out of scope.** Non-alloca memory follows the shared
(heap) model; only the alloca/lifetime side is designed here.

## Q12. Does the "stack frame" property need to become semantic?

Today "alloca in the entry block = static stack slot" is a convention enforced
by mem2reg and the inliner, and violated by coroutines, `parallel_alloca`
vectorization, and non-entry allocas. Open questions: does the representation
guarantee that addresses are lowered as frame offsets (UCG#312 says Rust does
*not* guarantee anything of the sort; Sanjoy Das, t/52381: "there is no
guarantee that it will actually 'allocate' memory from the stack frame … may
promote the memory to registers or even demote it to a heap allocation")? If
not, what does "address identity of locals" even mean? If yes, how is that
reconciled with SROA/registers (`alloca` becoming SSA values has no address)?

## Q13. How is the model kept aligned with the "provenance vs address" split?

The 2025–2026 framework distinguishes address capture from provenance escape
(`captures`, `ptrtoaddr`, allocator provenance). Pointer `icmp` is address
capture; lifetime is (partly) provenance; the alloca identity problem spans
both. The split is not yet stable even in the middle end: SCEV used to parse
`ptrtoint` as `ptrtoaddr`, silently dropping provenance on re-expansion
(Discourse t/91675, fixed by removing the shortcut). The contested point:
which operations
are allowed to observe identity (`ptrtoint`? `ptrtoaddr`? `icmp`? `memcmp`
of bytes?), and can an alloca identity be defined purely in terms of address
bits once `ptrtoaddr` and `captures(address)` exist? The current answer —
`icmp` compares `ptrtoaddr` values — makes identity an address property,
which is exactly what conflicts with reuse.

**Project decision:** the instruction-level address/provenance split (what
`ptrtoint`/`ptrtoaddr`/`icmp` capture, how `inttoptr` resolves) follows the
shared model and is out of scope; the alloca-specific closure (one value per
live range, invalidation, reuse) is `04` C15.

## Q14. What about the interactions with memory tagging and fat pointers?

- `ptrtoaddr` was introduced for CHERI/AMDGPU; `icmp` on pointers now ignores
  non-address bits; pointer authentication (ptrauth) attaches external state
  to pointers. Stack representation must keep those orthogonal.
- HWASan/memtag uses the marker regions to decide tagging; a new
  representation has to expose the same region structure to the sanitizers
  (and `#157852` shows the sanitizer semantics is *stricter* than the
  LangRef's poison semantics).
- Non-integral pointer address spaces forbid `ptrtoint`; the address-identity
  model must not assume integers (the 2013 InstSimplify comment already notes
  the "which way does the stack grow" problem).

**Project decision: out of scope.** These are shared with heap; candidates
only need to stay orthogonal to non-address bits and tagging.
