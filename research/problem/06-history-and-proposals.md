# 06 — History and Proposals (2009–2026)

This is the historical record of how the current model came to be, what has
been proposed, and why nothing converged. It is organized as (1) a timeline,
(2) a catalogue of the design proposals with their fates, and (3) the recurring
meta-arguments.

## 6.1 Timeline

### 2009–2013: origin, first semantics, first defects

- **2009-01, #3733** — "Should be possible to share stack slots when variables
  have non-overlapping liveness." The motivation: after inlining, `a`'s storage
  is dead when `b`/`c` are used; stack slots should be shared. Chris Lattner
  points to `MemoryUseMarkers.txt` as the intended design ("The ideal solution
  would be to extend the IR with liveness information"); sunfishcode formulates
  the intended solution: "introduce a new intrinsic which marks the end of an
  alloca's lifetime, teach the inliner to emit these intrinsics as it inlines,
  and then teach codegen to use this information to minimize stack size."
- **2011, #10493** — lifetime markers block mem2reg/SROA; fixed by teaching
  those passes to look through them. First instance of "markers needed by
  codegen, obstacles to the middle end".
- **2012-09** — the modern StackColoring (Nadav Rotem, r163678; Discourse
  t/24512): lifetimes compute liveness intervals, broken intervals are thrown
  away (`ProtectFromEscapedAllocas`), plan: "disable the flag and find out what
  breaks … fix the broken user code or compiler passes … repeat." Also: the
  inliner's alloca-merging hack is to be removed; clang should emit markers
  more broadly.
- **2012-12, Discourse t/25721** — the original semantics and its author's
  disavowal. Nick Lewycky: markers ≈ "store of undef" plus strength; "the
  optimizer can't consider lifetime intrinsics to be no-ops unless it can
  prove it's looking at the first start or last end of that memory address.
  That's much worse than I thought it was when I first added these intrinsics.
  Sorry."
- **2013-05, #16467** — StackColoring merges slots although markers overlap,
  because `GetUnderlyingObjects` only looks 6 levels deep and ignores a subset
  of markers; "The semantics of lifetime.start/end currently aren't very well
  defined … Given that this affects the safeness of the StackColoring, this
  should probably be fixed."
- **2013-02 (git, commit b3e2d3a638e9)** — InstSimplify's pointer-comparison
  logic rewritten; the alloca/global "different non-empty allocations that
  exist at the same time have different addresses" assumption with the
  "stackrestore may alias" caveat and the tag idea ("a new kind of instruction
  kind specifically for static allocas") is written down. The comment survives
  essentially unchanged to 2026.

### 2014–2017: identity optimizations, frontend friction, well-formedness demands

- **2014-11, #21930** — the `new`/alloca comparison optimization; hfinkel notes
  the C++ CWG 1338 resolution ("storage disjoint from any other object") and
  the plan to clarify `noalias` returns. rnk: "nobody is allowed to invent new
  pointers to identified objects like allocas from ptrtoint."
- **2014-11, Discourse t/34243 / t/33018 + llvm-dev "lifetime.start/end
  clarification" (Arnaud de Grandmaison, 2014-11-04)** — clang experiments:
  enabling lifetime markers for unnamed temporaries/small objects caused
  bootstrap miscompiles; Arnaud calls it "a lurking bug today in-tree, and
  changing the size threshold for marker insertion is enough to trigger it".
  The mailing-list post is the original of the #28641 case: "What is supposed
  to happen when a 'lifetime.end size, ptr' is not matched with a
  'lifetime.start size, ptr'? … today's implicit assumption may be broken at
  any time." The 32-byte threshold in clang comes from this era. The thread
  also contains the per-path reading of the original semantics (Philip
  Reames: "The lifetime markers segment the path into live, and dead regions,
  but only on that specific path"), Reid Kleckner's loop unrolling
  `{end, use, end}` examples, Nick Lewycky's multi-start questions, and
  Chandler Carruth's constraint that lifetime handling must not depend on
  "where the memory comes from" ("We could reasonably want to do
  stack-to-heap or heap-to-stack changes … those should be totally orthogonal
  to managing lifetimes") — a position that the eventual 2020 alloca-only
  restriction (`#149310`) directly reverses.
- **2015-02, Discourse t/35591** — Björn Steinbrink's Rust experience: "I
  made the lifetime regions as small as possible, and sometimes an alloca
  starts its lifetime too late for the [memcpy] optimization to happen"; the
  proposed fix, "Optionally extend alloca lifetimes to allow for callslot
  optimization" (D7984), was eventually realized by MemCpyOpt extending
  lifetimes years later. Requirement surfaced: marker placement is a
  trade-off — tight regions enable reuse but disable other optimizations.
- **2015-09, Discourse t/38305** — "Comparing stack addresses and function
  args": Majnemer's `byval`/local coalescing example; preames' D13358
  ("unguessable allocas"); Hal Finkel's consistency requirement; Dan Gohman:
  "icmp folding shouldn't consult alias analysis".
- **2015-10-07, commit f1f36517b7c6 (Hans Wennborg)** — `foldAllocaCmp`
  introduced: "InstCombine: Fold comparisons between unguessable allocas and
  other pointers". The commit message already contains the consistency
  problem: "The tricky part is keeping the act consistent: if we fold p == &x
  to false in one place, we must make sure to fold any other comparisons based
  on those pointers similarly. To ensure that, we only fold when &x is
  involved [in a single comparison]"; nikic's 2023 change
  (a75974516903, D144492) folds all comparisons at once instead.
- **2016, D18827 (commit 879ad8fa9998)** — StackColoring's forward dataflow
  and `stackcoloring-lifetime-start-on-first-use=true` (the behavior behind
  #132085) is introduced by Than McIntosh to "increase the number of stack
  variables we can overlap".
- **2016-06, #28641** — clang cannot emit matched `lifetime.start`/`end` pairs
  for `goto`/computed-goto; "intrinsics that claim to have control dependence
  … but do not model that control flow in some form" generate "no end of
  problems".
- **2017-03, Discourse t/44430** — Polly SPEC 444.namd miscompile from
  conditional `lifetime.start`; requests for verifier-enforced well-formedness
  (dominance; joint (post-)dominance; "every path to end passes a start");
  rnk: "poorly specified and need to be replaced"; Daniel Berlin: "'Before' is
  not a well-defined term".
- **2017-10, #34450** — `foldAllocaCmp`'s single-use rule + loops: comparing
  against all addresses returns unreachable. Ralf Jung already notes that
  pointer comparison "can be non-deterministic" in the 2017 status quo, and
  sanjoy articulates the consistency requirement ("make sure we fold *all*
  compares").

### 2018–2021: the semantic debate and the LangRef retrofit

- **2019-06, #43687 / bugzilla 44342** — `u == v` false while `u - v == 0`;
  efriedma: "non-aliasing doesn't mean non-equal … The comment to justify the
  current transform explains the relevant considerations, mostly… but it isn't
  considering stack coloring as it currently exists in LLVM."
- **2019-06, rust#61849** — `StorageRefresh`: Ralf Jung's "address of x may
  change after it is re-initialized" for moved-out locals; eddyb's
  `StorageRefresh` sketch; tmiasko later shows the ASan use-after-move
  diagnosis this would enable and notes that a pair of markers makes a slot
  "degenerate" (hence not reused).
- **2020-06-18, #45725** filed (Bugzilla 46380): the `@compare` IR reproducer,
  prompt from Eli Friedman's #33896 comment 99 ("icmp is defined to just take
  the raw pointer bits as an integer … If some transform isn't consistent with
  this, please file a bug").
- **2020-08, #46434 (bugzilla 47090)** — the `unnamed_addr` function-pointer
  analogue: `icmp` of two unnamed functions gives inconsistent results
  (folded to false once, merged to the same address later). Fixed in October
  2020 with commits d751f86/38399ced95b by enforcing a consistent choice (a
  merge decision that is made once). Shows LLVM *can* implement "may or may
  not be equal, but consistently" — for globals/functions.
- **2020-06** — Alive2's model discussion in the issue: allocas with markers
  are allocated at `lifetime.start`, block ids, no two live allocas overlap,
  comparisons of non-overlapping-lifetime allocas may be either result. Miri's
  model (fresh block per `StorageLive`) is similar but permits address changes
  between live periods. Ralf Jung: LangRef says allocas are freed only at
  function return, so stack coloring "would be illegal"; efriedma: "it's
  illegal for stack coloring to allocate two variables whose address escapes at
  the same address … Obviously stack coloring does in fact allocate variables
  at the same address. And we can't fix it to match LangRef without causing a
  significant regression for C++ code."
- **2020-09, Discourse t/56555** — Michael Kruse's consistency rule ("for any
  execution path that reaches an @llvm.lifetime.end, all must go through a
  @llvm.lifetime.start"); jdoerfert: markers are always OK to remove.
- **2020-12 → 2021-02, Discourse t/57244 + llvm-dev "lifetime.start/end"** —
  the central debate (Juneyoung Lee, jdoerfert, Ralf Jung, Michael Kruse,
  jyknight), conducted in parallel on Discourse and the mailing list
  (companion of review D93376). The mailing list adds Ralf's monotonicity
  rule: "Lifetimes can only change if that does not add new observable
  behavior. For example, if two lifetimes overlap in the original program,
  then shrinking them is not allowed since that would make
  previously-definitely-inequal pointers now be potentially equal." Positions:
  - jdoerfert's model: lifetime = content property (`memset(undef)`), not an
    address constraint; never fold comparisons unless at least one address is
    unobserved; recommends "1) stop folding comparisons between different
    allocas if changing the address of both might be observable; 2) define
    lifetime markers to mean `memset(undef)`."
  - Juneyoung: content-only semantics breaks container invariants for escaped
    blocks; a syntactic "unobserved" flag is needed; stepwise semantics cannot
    depend on future observation; proposes `isCanonicalLifetimeStart`.
  - Ralf Jung: nondeterminism/commitment criterion ("coalescing is correct,
    folding is incorrect"); markers must be prescriptive (frontend needs to
    encode address constraints); pointer zapping is unacceptable for Rust
    unless opt-in; the "proper" design is alloca annotations, and the
    syntactic restriction is the recovery plan for markers.
  - jyknight: pointer zapping would make coalescing-with-escaped-addresses
    legal; jdoerfert: zapping breaks LICM/inliner hoisting.
  - Ralf's budget warning: any change that reduces optimization potential will
    be shot down.
- **2021-03 (commit c821ef451373, D94002)** — LangRef's Object Lifetime
  section and the lifetime intrinsic semantics are written *to match
  StackColoring's comment* (aqjune/nunoplopes) — the documentation is derived
  from the backend, not vice versa. The pre-existing wording ("a load before
  `lifetime.start` can be replaced with undef") is replaced.
- **2021-11, #51838** — LICM hoists/sinks accesses across `lifetime.end`; the
  load/store semantics debate (UB vs poison), leading years later to
  `#157852`.

### 2022–2024: Rust soundness, more duplicates, the captures split

- **2022-02, #54002** — `instsimplify` picks a guessed address for an unescaped
  `malloc` inconsistently with an out-of-line comparison; the FIXME in
  InstSimplify is the malloc analogue of the alloca consistency problem.
- **2023-02, rust#107975** — the safe-Rust miscompilation is filed as
  `I-unsound` + `P-high`; examples include a safe-code segfault. nikic
  investigates both repair directions:
  - "teaching the pass … to take into account whether the two alloca have
    overlapping lifetimes … doesn't sound like a sound optimization approach:
    the allocas might have overlapping lifetimes right now, but might become
    non-overlapping as a result of optimization";
  - "removing the disjoint alloca assumption does result in significant
    optimization regressions … 7zip … MyString.h#L250 … C++ … sret arguments
    are not always nocapture due to NRVO";
  - conclusion: "I don't see any solution to this apart from an explicit
    distinct address marker on the alloca."
  - tmiasko: stack coloring's `lifetime-start-on-first-use` "actively
    undermines such a guarantee, by shrinking an alloca live range towards
    first use" and gives the escaped-`g` counterexample.
- **2023-04, #43687 discussion / Rust tracking** — the issue is cross-linked
  into Rust as a soundness problem; "I'll hazard a guess that the answer is
  'no' [there is no plan]" (DoubleHyphen).
- **2023-05-08, #45725 comment 25 (efriedma)** — the requirement list and the
  malloc/free-style replacement sketch (quoted in full in `04`).
- **2024-06, #95630 / 2024-07 #99887 / 2024-09 #109204** — more duplicates
  (DSE + StackColoring; SystemZ); stack reuse improvement effort starts.
- **2024-09, Discourse t/81420** — the `captures` RFC: address capture vs
  provenance escape; "`icmp` … constitute[s] address captures, but not
  provenance escapes"; heap-to-stack needs address-capture tracking. PR
  #116990 (merged 2025-01) implements it; `captures(address)` "excludes
  anything that may affect object identity" (nikic, t/90326).
- **2024-09, rust#130388** — "compare against all possible addresses returns
  false" (the Rust analogue of #34450), P-low, with RalfJung's consistency
  criterion.

### 2024–2026: restrictions, poison semantics, standards movement, new stack constructs, provenance model

- **2024-03, WG21** — CWG 2822 "Side-effect-free pointer zap" accepted as a DR:
  the C++20 [basic.stc]/4 "invalid pointer values" paragraph is replaced by a
  contextual-validity rule in [basic.compound]; invalid-pointer equality is
  implementation-defined (value representation), not "any other use".
  Follow-ups in the C++29 cycle: P2414R10 (atomics/volatile "prospective
  pointer values"), P3347R4 (tighten IDB), P3790R1 (hashable `ptr_bits<T>`).
  The standards direction is toward stable bit representations and
  address-based equality for live objects, away from non-determinism.
- **2024–2026, WG14 TS 6010** — the provenance-aware memory-object-model TS
  (N2676; zap papers N2369/N2443 with WG21 counterpart P1726R5): storage
  instances, provenance, `kill` at lifetime end, abstract addresses that are
  unique and constant during a lifetime; the normative text requires `==`
  operands to be valid while the normative-annex model permits
  liveness-independent equality (an unresolved internal contradiction per the
  language digest).

- **2025-03, #131927 / #132085** — tmiasko's pair of structural issues:
  InstCombine's empty-pair removal changes behavior; StackColoring merges
  overlapping escaped lifetimes and can clobber live storage. GCC PR 119472 is
  filed with the same reproducer ("Borderly wrong-code only" per a later GCC
  comment).
- **2025-05, rust#141021** — another real-world manifestation (equal `u64`s
  comparing unequal).
- **2025-07, #149310 / #150248** — nikic restricts lifetime intrinsics to
  allocas and removes the size argument; motivation: "Stack coloring can only
  work correctly if all lifetime markers for an alloca are analyzable"; notes
  that balanced/nested marker order "doesn't matter right now as long as the
  interference graph is preserved. We'd want this property though for a more
  intrusive redesign of lifetime intrinsics, along the lines of what is
  discussed in #45725." Also introduces ad-hoc marker dropping in
  CoroEarly/SafeStack/ASan/InferAddressSpaces.
- **2025-07, #45725 comment 36 (tmiasko)** — proposal: when folding a
  possibly-overlapping comparison, InstCombine inserts
  `start(x); start(y); end(y); end(x)` at entry to *ensure* disjointness;
  "Note that this approach requires resolving #131927."
- **2025-07, #143800 / #169361 / Julia #62369** — a new StackColoring prototype
  (unchanged assumptions, better algorithm; efriedma asks whether it will
  expose the lifetime issues more often); the "behavior depends on never
  executed code" issue; Julia opts into first-use semantics deliberately.
- **2025-09, #157852** — LangRef: load from a dead stack object is `poison`,
  store is UB. Rationale: loads from allocas are speculatable, stack coloring
  is compatible with poison. The open consequence: sanitizer instrumentation
  and GVN PRE (#194940, #132952) need to be taught the new rule.
- **2025-11, Discourse t/88931** — a frontend author asks whether nested
  `lifetime.start` regions for one alloca are valid after its output was
  optimized into that shape; the answer is that the markers are not
  reference-counted (the first `end` takes effect) while the verifier accepts
  the IR. A fresh, independent confirmation that producers cannot express
  nested scopes and that the verifier cannot help.
- **2025-12, #163936** — LangRef: pointer `icmp` compares only address bits
  (`ptrtoaddr`), motivated by CHERI/AMDGPU fat pointers; does not address
  alloca identity.
- **2026-03, #186811 (`structured.alloca`) / t/90027 / t/90106
  (`parallel_alloca`)** — new allocation instructions appear; both are
  explicitly shaped by #45725 (lifetime support on `structured.alloca` is
  "annoying but probably unavoidable"; `parallel_alloca` avoids lifetime
  intrinsics entirely; efriedma: "instructions don't have identity: they can
  be cloned/merged/etc." and proposes an anchor token).
- **2025-08, #153917 / #185646** — the upgrade-path cost of the marker
  changes: trunk cannot build with an LLVM 21 host when AutoPGO mixes old
  (two-argument) bitcode with the new (one-argument) intrinsic signature;
  LLVM 21.1's clang cannot read bitcode containing the new single-argument
  markers. Both are direct evidence for the "existing IR needs an upgrade
  path" budget item (04 C12).
- **2026-05, #196468 / #196542** — `setjmp`/`longjmp`: StackColoring merged
  slots on disjoint paths without accounting for `returns_twice` call sites
  (a slot escaped before the `longjmp` and was reused after control
  returned). Fixed by treating all slots conservatively in functions that
  expose `returns_twice`.
- **2026-04→09, #191909 / #160640** — more marker bookkeeping in passes: the
  mem2reg rewrite now replaces each marker with `store undef` so promotion can
  reason about the lifetime boundary, and ControlHeightReduction now drops
  lifetime annotations where it cannot preserve them (the same "delete the
  annotation" pattern as #149310's follow-ups).
- **2026-06→08, Discourse t/91106 (`Allocator Provenance Model`)** — the heap
  mirror of the problem: `address_unpredictable` and `alloc_disjoint` become
  explicit `allockind` properties, decoupled from `noalias`; "assumptions about
  allocation addresses should be decoupled from noalias and moved to allockind
  properties"; provenance tree with permissions; masked permissions behave
  like allocas after `lifetime.end` (loads poison, stores UB).
- **2026-04→09, #194940 / #132952 / #211179** — GVN PRE above `lifetime.start`
  fixed by treating markers as may-alias clobbers; the marker-hoisting
  miscompile in EarlyMachineLICM fixed by declaring `LIFETIME_*` not safe to
  move.
- **2026-08, Discourse t/91675** — SCEV represented `ptrtoint` as
  `ptrtoaddr`, losing provenance when expanding SCEVs back to IR; another
  instance of the address/provenance split being load-bearing for the
  semantics, fixed by dropping the shortcut.
- **2026-10, #230810 (`llubi`)** — dtcxzyw, on LLVM's new interpreter:
  "The real problem is the provenance of stack objects across their 'alive
  ranges' … I guess the final solution is to make `lifetime.start` return a
  pointer like `invariant.start` and `launder.invariant.group`." nikic replies
  that the most relevant alternative design is efriedma's malloc/free-style
  comment (#45725 comment 25). The proposal to invalidate provenance at
  markers "violates the basic property of SSA!!!" if GEPs are moved across.

## 6.2 Proposal catalogue

Each entry: idea, sources, status/failure reason.

### P1. Content-only semantics: lifetime = "store of undef" (memset(undef))

- Sources: Nick Lewycky (t/25721, 2012), jdoerfert (t/57244 Q1/A1, 2020),
  rnk ("memset of undef", t/44430), `#157852` (partially: load → poison).
- Idea: markers only set memory contents to undefined; they say nothing about
  addresses. Disjointness for stack reuse is derived from *use* ranges, not
  markers.
- Failure reasons: (a) it does not give the frontend a way to encode address
  constraints (Ralf's prescriptiveness argument); (b) escaped allocations
  still need stable distinct addresses for container semantics (Juneyoung);
  (c) removing the address semantics of markers "forbids StackColoring to
  exploit lifetime markers, which it currently does and I am not sure we can
  afford to do that" (Michael Kruse); (d) `memset(undef)` itself is not
  implementable as a real store (it makes the memory contents defined!), and
  the existing semantics are "the tiniest bit stronger" (Lewycky).
- Status: not adopted as the whole semantics; the *load* half is now
  LangRef practice (poison loads).

### P2. Prescriptive lifetime regions (frontend-declared address constraints)

- Sources: Ralf Jung (t/57244), implicit in the current frontend usage of the
  markers for stack reuse, LangRef's original claims (pre-2021: "freed at
  function return").
- Idea: the frontend declares the regions in which each allocation is live;
  later passes must not coalesce allocations whose declared regions overlap,
  but may coalesce those whose regions are disjoint; markers are guarantees,
  not hints.
- Failure reasons: markers can be moved/deleted/shrunk by optimization; the
  backend shrinks use ranges anyway (`lifetime-start-on-first-use`); inlining
  creates overlapping ranges for one instruction; marker *multiplicity*
  silently switches the backend between the first-use regime (one pair) and a
  conservative marker-based regime (more than one pair), so the declared
  regions are not what the consumer reads (`05` §5.1.5); the model must then
  forbid the many transformations that currently move markers (#131927/#169361
  show the observedness dependency).
- Status: this is what the current LangRef half-heartedly says; nobody can
  implement it with the current syntactic carriers.

### P3. Syntactic restrictions / canonical marker shapes

- Sources: Juneyoung Lee (D93376-era, t/57244: alloca-only, canonical pointer
  shapes, `isCanonicalLifetimeStart` query; ASan's needs), Michael Kruse/
  Daniel Berlin (dominance and path-consistency rules, t/44430), `#149310`
  (alloca-only, merged), nikic ("balanced bracket sequence" wanted for a
  redesign).
- Idea: make the marker-region mapping syntactically checkable; passes that
  cannot satisfy it must drop the markers.
- Failure reasons: frontends cannot always emit well-formed markers (goto,
  EH); ASan itself violates the restriction (`__asan_stack_malloc_N`);
  jdoerfert: "syntactic restrictions are rarely helpful"; enforcing with the
  verifier would reject real IR; `#149310`'s follow-ups show the cost (ad-hoc
  marker dropping in many passes).
- Status: partially adopted (alloca-only, size dropped), explicitly *not*
  sufficient ("We'd want this property though for a more intrusive redesign").

### P4. Explicit distinct-address tag on allocas

- Sources: nikic (rust#107975: "an explicit distinct address marker on the
  alloca", analogy to `unnamed_addr`), Ralender (#143800: tag allocas and tag
  them when an `icmp` fold consumes the distinctness; "it would not be legal
  to remove a tag from an alloca under any circumstances"), Dan Gohman's 2013
  comment ("a new kind of instruction kind specifically for static allocas").
- Idea: allocas that must not be coalesced carry an attribute; stack coloring
  excludes tagged allocas; folds use the tag as the precondition.
- Open problems: inlining creates logically distinct variables per instruction
  (tags must be split, or alloca identity must move to a token); a fold that
  *adds* a tag is no longer a pure simplification; bitcode/ABI compatibility;
  interaction with `sret` (where the identity is the caller's storage);
  optimization potential lost for tagged (typically escaped) allocas.
- Status: not implemented; closest to a consensus direction on the LLVM side.
  The only mechanism by which a marker-based tag prevents reuse *today* is the
  "degenerate slot" switch (a second marker pair makes StackColoring use the
  declared regions), and the protection does not survive one InstCombine run
  that removes the empty tag pairs (verified: `reproducers/ir/24`,
  #131927). Any tag design therefore needs both verifier-enforced marker
  preservation and the backend's region semantics to actually read the tag.

### P5. `malloc`/`free`-style properly nested (de)allocations

- Sources: efriedma (#45725 comment 25, 2023): "intrinsics that have semantics
  similar to 'malloc' and 'free', with the restriction that the allocations
  have to be properly nested… Each allocation uniquely happens at one point in
  the function, and you have to free allocations in the reverse order they
  were allocated"; nikic's pointing to it in #230810 (2026) as "probably the
  most relevant comment for an alternative design".
- Idea: allocation identity = dynamic activation of an allocation point; free
  in reverse order; lowering to static frames by push/pop; `icmp` folding
  rule: overlapping lifetimes fold, non-overlapping do not; EH needs
  annotations.
- Failure reasons: none definitive yet; "I don't expect I'll have time to try
  to implement this" (efriedma); the nesting restriction conflicts with C
  `goto`/loop patterns and with the `lifetime.start`-on-live "refresh"
  semantics; relates to `runtimes`-style "stack save/restore" nesting.
- Status: the most cited "design direction", not designed.

### P6. Value/token-carrying markers (fresh pointer per lifetime; memory SSA)

- Sources: Peter Goodman (pag) and nlopes (t/72697: value-producing lifeline /
  "memory SSA … is the way to go"); jdoerfert (t/57244: "a lifetime marker
  that spits out a new pointer value instead of reusing the old one");
  dtcxzyw (#230810: "make `lifetime.start` return a pointer like
  `invariant.start`"); efriedma (`parallel_alloca_anchor` token, t/90106);
  MLIR's `alloca_scope`-style token patterns.
- Idea: the marker produces a new SSA value (token/pointer); uses inside the
  region must go through the value; identity is fresh per lifetime; def-use
  makes post-region uses detectable; "no peeking into the future".
- Open problems: SSA value must be usable for addresses computed outside the
  region (GEPs above `lifetime.start`, hoisting address computations across
  markers is currently legal and required, e.g. coroutine address stability);
  dtcxzyw: "Moving a GEP across lifetime markers may yield different
  behaviours. … it violates the basic property of SSA!!!"; how to lower
  without dynamic allocation; how `icmp` of values from different ranges
  behaves; token must survive cloning/merging of the anchor instruction.
- Status: repeatedly reinvented; no design or implementation.

### P7. Pointer zapping (pointers become indeterminate at lifetime end)

- Sources: C11 6.2.4p2, C++20 [basic.stc]/4 as interpreted by rnk/jyknight
  (t/57244); rnk's "unmatched intrinsics" regime; jyknight's example.
- Idea: deallocation invalidates pointers; comparisons after death may be
  indeterminate, which makes coalescing with escaped addresses legal.
- Failure reasons: safe Rust must not become UB (Ralf); it breaks hoisting of
  address computations across markers (jdoerfert); LLVM IR explicitly says
  `icmp`/`ptrtoint` on dead objects return valid results (Object Lifetime);
  requires an explicit zapping point to be implementable.
- Status: rejected as a general model; "opt-in from the frontend" suggested
  (Ralf); no concrete proposal.

### P8. Two-block allocation model (guess-proof allocation)

- Sources: Juneyoung Lee (t/57244), paper ACM 10.1145/3276495 ("Reconciling
  high-level optimizations and low-level code in LLVM").
- Idea: each allocation nondeterministically returns one of two blocks; the
  other is invalid but retained until deallocation; guessing the address from
  the layout is thus UB; still gives escaped disjointness.
- Status: research model; not proposed for adoption in LLVM; relevant as an
  existence proof that address non-determinism + disjointness can coexist.

### P9. "Unobserved"/"unguessable" alloca attribute or precondition

- Sources: preames' D13358 (2015), Juneyoung's "unobserved flag" (t/57244,
  attributed to Nicolai), jdoerfert's precondition 1 ("fold only if changing
  the address is unobservable"), #34450's `foldAllocaCmp` single-use rule (the
  syntactic proxy in use), nikic's `address_unpredictable` for heap (t/91106).
- Idea: mark allocations whose address may be chosen freely; folds are allowed
  only then; all other allocations behave like normal memory objects.
- Failure reasons: "observedness" is not stepwise (Juneyoung); attributes can
  be introduced by optimizations (loop versioning creates `ptrtoint`s); the
  frontend has to set it correctly; needs a consistency regime across all
  observations.
- Status: not adopted for allocas; proposed for heap in the 2026 provenance
  RFC (`address_unpredictable`, `alloc_disjoint`). Those properties are *not*
  in this checkout: there is no `address_unpredictable`/`alloc_disjoint`
  attribute and no `llvm.provenance.*` intrinsic anywhere in the tree, so the
  RFC is a design document, not an implemented model.

### P10. Heap allocator provenance model (framework to align with)

- Sources: Discourse t/91106 (`Allocator Provenance Model`, nikic, 2026);
  `captures` RFC t/81420; `#149310`'s `allocate.provenance`/`free.provenance`
  idea for non-allocas.
- Idea: provenance is created/destroyed explicitly (`llvm.provenance.alloc`/
  `dealloc`); address-identity assumptions become orthogonal properties
  (`address_unpredictable`, `alloc_disjoint`); masked permissions behave like
  allocas after `lifetime.end`; nested allocations with deallocated parents
  are UB for now.
- Status: RFC with planned implementation (none of the proposed intrinsics
  or attributes exist in this checkout); orthogonal to the stack problem but
  likely the framework the stack solution must fit into ("this RFC explicitly
  mentions allocas/globals as things that allocations can overlap with").

### P11. Balanced-bracket / nesting requirement (compatibility form)

- Sources: nikic (#149310: "does the order of lifetime markers matter? … We'd
  want this property though for a more intrusive redesign"), efriedma
  (#45725 comment 25: "properly nested"), dtcxzyw (#149310: "the start-end
  sequence should look like a balanced bracket sequence").
- Idea: require (and verify) that per alloca the markers form properly nested
  regions, so that the live set is a stack. Necessary for any design that
  assigns identity per *region* rather than per instruction.
- Status: recognized requirement; not implemented; frontends currently violate
  it (`#28641`, inlining).

### P12. Rust `StorageRefresh` / fresh allocation per live period

- Sources: rust#61849, UCG#129, PR #126154 (StorageLive-on-live = refresh),
  Miri's operational model.
- Idea: a move/dead/local-reuse causes a storage refresh; the value gets a new
  object identity (address may change); old pointers become invalid.
- Status: partially specified/implemented in Rust; LLVM has no corresponding
  construct; the closest is `lifetime.start` on an already-dead alloca. Any
  LLVM design that wants Rust to use it must support "fresh identity per live
  period" without invalidating hoisted address computations (C6).

### P13. Backend stopgaps (not designs)

- `ProtectFromEscapedAllocas` (off by default), `-no-stack-coloring`,
  `stackcoloring-lifetime-start-on-first-use=0` (all are escape hatches with
  measured or anecdotal cost).
- `#211179`: mark machine-level `LIFETIME_*` not movable.
- `#157852`: load → poison.
- `#149310`/`#150248`: restrict and shrink the marker surface.
- `#131927` in-progress fix: don't delete empty pairs of captured allocas
  (benchmarked).
- These show the current strategy: reduce the surface area of the unsound
  behavior rather than define semantics.

## 6.3 Recurring meta-arguments

1. **"The markers can't be declarative and movable at the same time."**
   Either they are hints (then they cannot carry the reuse guarantee the
   frontend needs: Ralf's prescriptiveness point), or they are guarantees
   (then the many transformations that move/delete them must be forbidden:
   Polly, inlining, InstCombine, SROA, MemCpyOpt, JumpThreading, GVN...).
2. **"Semantics cannot depend on future observation."** Any model whose meaning
   needs "is this address observed elsewhere?" is not stepwise (Juneyoung,
   nlopes, dtcxzyw). The current model hides this in `foldAllocaCmp`'s
   syntactic-use proxy, which is why #34450 exists.
3. **"Folding and coalescing must be consistent commitments."** Once a
   comparison is folded, the compiler has committed to a layout (Ralf). Any
   transform that later coalesces must respect the commitment.
4. **"Anything that reduces optimization potential will not be accepted."**
   Ralf's budget warning; nikic's measurement of the 7zip regression; Ralender
   and the #131927 benchmarks. This is why "just remove the fold" and "just
   disable coloring" are both dead ends.
5. **"The fix must be verifiable from the IR."** Verifier-checkable
   well-formedness was requested in 2017 (Kruse) and is now an explicit
   project constraint. Every proposal that depends on dynamic properties or
   use-walking is rejected on these grounds.
6. **"The representation must be the same for all producers."** Frontends
   (clang, CIR, flang, Rust, Julia, MLIR), transforms (SROA, coroutines,
   sanitizers) and new allocation forms (`structured.alloca`,
   `parallel_alloca`) all have to agree; the current model is patched
   differently in each (drop markers here, keep them there).
7. **"Any guarantee must survive canonicalization."** The current model lets
   one pass add a marker pair as a guarantee and the next pass delete it as an
   empty range (the tag proposal vs. #131927), or lets the number of marker
   pairs decide which backend regime applies (`05` §5.1.5). A design that
   carries semantic weight in marker *placement* must make that weight
   visible to, and preservable by, every pass — or not carry it there.
