# 08 — Source Index

Everything read or consulted for this dossier, with one-line relevance notes.
`work/deep-research/notes/` contains the raw dumps of the GitHub issues/PRs
(issue body + all issue comments; see the coverage limits in §8.8);
`work/deep-research/platforms/` contains the platform digests (both under the
gitignored `work/` directory).

## 8.1 Core LLVM issue

- **#45725** — "incorrect transformation around icmp: unclear semantics of
  'lifetime' intrinsics leads to miscompilation" (RalfJung, 2020-06-18; 37
  comments; state open; also Bugzilla 46380 / `llvm-bugzilla-archive#46380`).
  The canonical issue: `@compare` reproducer; Alive2/Miri semantics exchange;
  efriedma's requirement list and malloc/free-style design sketch; Ralf Jung's
  crossing-branches counterexample; nikic's empty-pair counterexample, "explicit
  distinct address marker" and llvm-test-suite regression measurement;
  tmiasko's marker-insertion proposal; the "folding and coalescing must be
  consistent" criterion. <https://github.com/llvm/llvm-project/issues/45725>

## 8.2 LLVM issues and PRs (by topic)

### Miscompilations and semantic defects

- **#131927** — InstCombine removes empty lifetime ranges, changing behavior.
  Open. <https://github.com/llvm/llvm-project/issues/131927>
- **#132085** — StackColoring merges overlapping escaped lifetimes
  (`lifetime-start-on-first-use`); `icmp` returns 1 and stores clobber live
  storage; contains nikic's "both outcomes are legal" position, tmiasko's
  counter-position and Adam's inlining argument, and nikic's later concession
  that the assumption "is probably wrong". Open.
  <https://github.com/llvm/llvm-project/issues/132085>
- **#169361** — behavior of lifetime intrinsics depends on never-executed
  code. Open. <https://github.com/llvm/llvm-project/issues/169361>
- **#16467** — StackColoring wrongly merges slots because
  `GetUnderlyingObjects` hides markers (2013). Open.
  <https://github.com/llvm/llvm-project/issues/16467>
- **#34450** — `foldAllocaCmp` does not check loops ("compare against all
  addresses"); the single-use consistency proxy. Open; current clang
  compiles the reproducer to a direct call (unrelated loop analysis).
  <https://github.com/llvm/llvm-project/issues/34450>
- **#43687** — `u == v` false while `u - v == 0` (saved bits of dead locals).
  Open; the `memcmp` variant is consistent in this checkout (see `03` A5).
  <https://github.com/llvm/llvm-project/issues/43687>
- **#51838** — LICM hoists/sinks memory accesses out of dead stack objects.
  Open; source reproducer independently invalid; no live reproducer found in
  this checkout (see `03` C4). <https://github.com/llvm/llvm-project/issues/51838>
- **#54002** — instsimplify picks a malloc address inconsistently. Open (with
  the InstSimplify FIXME); the exact contradiction is suppressed by the
  capture tracker, and the fold keys off `allockind` (see `05` §5.2.3).
  <https://github.com/llvm/llvm-project/issues/54002>
- **#57725** — stack-coloring merges slots whose addresses are `ptrtoint`ed
  and compared. Open. <https://github.com/llvm/llvm-project/issues/57725>
- **#95630** — StackColoring merges a captured alloca after
  `lifetime.end`; closed as duplicate of #45725.
  <https://github.com/llvm/llvm-project/issues/95630>
- **#99887** — DSE + StackColoring remap a compared address (SystemZ). Open.
  <https://github.com/llvm/llvm-project/issues/99887>
- **#126252** — StackColoring marks a slot dead while its address is used in a
  comparison. Open. <https://github.com/llvm/llvm-project/issues/126252>
- **#46103** — StackColoring mutates IR after the phase where IR is otherwise
  frozen, producing invalid IR. Open.
  <https://github.com/llvm/llvm-project/issues/46103>
- **#13879** — miscompiled one-past-the-end pointer comparison (closed).
  <https://github.com/llvm/llvm-project/issues/13879>
- **#51912** (Bugzilla 52570) — invalid codegen when comparing a pointer to
  one past the end and then dereferencing it. Open; the C11 6.5.9p6 adjacency
  rule vs. LLVM's provenance model.
  <https://github.com/llvm/llvm-project/issues/51912>
- **#21930** — comparison between `new` pointer and stack address not
  optimized away (closed 2014; origin of the `noalias`-return reasoning).
  <https://github.com/llvm/llvm-project/issues/21930>
- **#37090** — struct return miscompilation with escaped address (closed).
  <https://github.com/llvm/llvm-project/issues/37090>
- **#60696** — "Miscompilation: Equal pointers compare as inequal" (closed).
  <https://github.com/llvm/llvm-project/issues/60696>
- **#141892** — SimplifyCFG speculates a load of a dead object (closed; the
  closing rationale is inferred to be `#157852`'s poison-load rule, which the
  issue links).
  <https://github.com/llvm/llvm-project/issues/141892>
- **#132952**, **#194940** — GVN hoisted loads above `lifetime.start`; fixed
  by treating markers as may-alias clobbers in MemoryDependenceAnalysis.
- **#151785**, **#167733** — GVN/JumpThreading produced non-alloca lifetime
  operands after `#149310`; fixed by dropping/rewriting markers.
- **#66403** — invalid lifetime intrinsic after MemCpyOpt (open).
- **#104776** — SelectionDAG mishandles lifetimes with multiple objects (the
  select/phi case that motivated `#149310`; now rejected by the verifier).
- **#88806**, **#86580** — coroutine frame placement depends on
  `lifetime.end` presence (closed; frame-size bug).
- **#87446**, **#39573**, **#43598** — stack frame bloat; missing lifetime
  markers for temporaries. #87446 is closed; #39573 and #43598 are open.
- **#53978** — missed optimization due to `lifetime.end` placement. Open.
- **#47253** — NPM inliner no longer does alloca merging (closed).
- **#109204** — "Improve stack slot reuse" (coordinates the effort: root
  causes, temporaries, merging the two coloring passes). Open.
- **#143800** — new StackColoring algorithm prototype (open; efriedma's
  lifetime-issues question in review; 0% exec time, 0% compile time, −0.1%
  code size, −1.4% stack space reported).
- **#68746**, **#68747** — clang emits no lifetime markers for compound
  literals/returned aggregates (#68746 closed, #68747 open).
- **#31446** — lifetime issue with a const reference to a temporary (closed).
- **#28641** (Bugzilla 28267) — C allows jumping over `lifetime.start`;
  resolved by clang *suppressing* markers for bypassed declarations
  (`PR28267` in `CGDecl.cpp`). Closed.
- **#10493** — mem2reg/SROA blocked by lifetime markers (closed 2011).
- **#3733** — the original stack-slot-sharing request (closed 2022-11-24, not
  2017). <https://github.com/llvm/llvm-project/issues/3733>
- **#43598** — C++ temporaries/coroutines stack bloat (open).
- **#102823** — "A question about the ordering of allocas" (closed): no
  specified allocation order for non-dynamic allocas; the gtest
  stack-grows-down idiom relies on unspecified behavior.
- **#145801** — mixed VLAs and `alloca` cause an early stack pop
  (miscompilation, open).
- **#196468** / **#196542** — `setjmp`/`longjmp`: StackColoring merged slots
  on disjoint paths without accounting for `returns_twice`; fixed by treating
  slots conservatively in such functions (2026-05).
- **#153917** / **#185646** — upgrade-path cost of the marker changes:
  AutoPGO mixing old/new lifetime signatures fails to build/read; evidence
  for the bitcode-compatibility constraint.
- **#71416** (Rust) — unsized locals: lifetimes on a GEP of an alloca.

### Semantic decisions / IR changes

- **#33896** — "InstCombine cannot blindly assume that inttoptr(ptrtoint x)
  -> x" (open; Eli Friedman's comment 99 is the prompt for #45725).
  <https://github.com/llvm/llvm-project/issues/33896>
- **#149310** — `[IR] Only allow lifetime.start/end on allocas` (merged
  2025-07): removes non-alloca lifetimes; ad-hoc marker dropping in
  CoroEarly/SafeStack/ASan/InferAddressSpaces; notes the balanced-bracket
  requirement for a redesign.
- **#150248** — `[IR] Remove size argument from lifetime intrinsics` (merged
  2025-08); removes prefix-of-alloca lifetimes (which stack coloring mostly
  ignored anyway).
- **#157852** — `[LangRef] Specify that load of alloca outside lifetime is
  poison` (merged 2025-09); rationale about speculatable loads and stack
  coloring; consequences for sanitizers and GVN (the commit message names
  LICM store scalar promotion as the remaining violating transform).
- **#163936** — `[LangRef] Specify icmp on pointers to only compare address`
  (merged 2025-12; `ptrtoaddr` semantics; motivated by CHERI/AMDGPU).
- **#139357** — `[IR] Introduce the ptrtoaddr instruction` (merged 2025-08;
  RFC "Clarifying the semantics of ptrtoint", Discourse 83987).
- **#116990** — `[IR] Introduce captures attribute` (merged 2025-01;
  address capture vs provenance escape; RFC Discourse 81420).
- **#160913** — `!captures` metadata (merged 2025-10-01).
- **#211179** — `[CodeGen] Mark LIFETIME_START/END as not safe to move`
  (merged 2026-07; EarlyMachineLICM hoisted markers; implemented in
  `MachineInstr::isSafeToMove` via `isLifetimeMarker()`).
- **#186811** — `[IR] Add @llvm.structured.alloca` (merged 2026-03; opaque
  physical layout; lifetime intrinsics explicitly allowed; RFC Discourse
  90027).
- **#191909** — `[PromoteMemToReg] Insert store undef when removing lifetime
  markers` (merged; mem2reg now materializes the lifetime boundary).
- **#160640** — ControlHeightReduction drops lifetime annotations where it
  cannot preserve them (the pass-level "delete the annotation" pattern).
- **#104788** — SimplifyCFG lifetime/marker handling (history commit).
- **#90265** — CoroSplit lifetime/marker handling (history commit).
- **#135382** — SROA load-only promotion across lifetimes (history commit).
- **#67526** — NOT the captures attribute (an unrelated MLIR NVGPU rename);
  noted to prevent a propagated misattribution. The captures attribute is
  #116990.

### Bugzilla archive (transferred issues)

- **llvm-bugzilla-archive#46380** — same text as #45725.
- **llvm-bugzilla-archive#47090** / **llvm/llvm-project#46434** — `icmp`
  gives inconsistent results for unnamed functions (closed; fixed in Oct 2020
  by enforcing a consistent merge choice for `unnamed_addr`).
- **llvm-bugzilla-archive#52570** / **llvm/llvm-project#51912** — invalid
  codegen comparing a one-past-the-end pointer and then dereferencing it
  (open).

## 8.3 Rust

- **rust-lang/rust#107975** — "Miscompilation: Equal pointers comparing as
  unequal" (open, `I-unsound`, `P-high`). The central Rust tracking issue:
  safe-code segfault, black_box sensitivity, nikic's analysis, Ralf Jung's
  crossing-branches counterexample and nikic's empty-pair counterexample,
  tmiasko's first-use analysis, #141021 reference.
  <https://github.com/rust-lang/rust/issues/107975>
- **rust-lang/rust#42371** — "Semantics of StorageLive in loops" (closed).
  Redundant `lifetime.start` behavior; Miri/Alive2 storage models; the
  StackColoring comment quote.
- **rust-lang/rust#61849** — "Recycle storage after move" (open).
  `StorageRefresh`; address change after re-initialization; ASan
  use-after-move; "degenerate" slot note.
- **rust-lang/rust#68622** — StorageLive/StorageDead may be unnecessary
  (open).
- **rust-lang/rust#21786** — "Revise usage of LLVM lifetime intrinsics"
  (closed 2025). Short lifetimes block memcpy/black_box optimizations;
  MemCpyOpt now extends lifetimes.
- **rust-lang/rust#35171** — LLVM lifetime intrinsics and MIR (closed).
- **rust-lang/rust#130388** — comparing against all addresses returns false
  (open, P-low; LLVM #34450 family; Ralf Jung's commitment criterion).
- **rust-lang/rust#141021** — equal `u64`s compare unequal (closed; #107975
  manifestation).
- **rust-lang/rust#116913** — incorrect integer comparison in release build
  (closed; same family).
- **rust-lang/rust#126154** — StorageLive refresh semantics (merged; UCG#129
  resolution).
- **rust-lang/rust#98896**, **#99160** — StorageDead dominance, StorageLive
  on live locals (closed).
- **rust-lang/rust#132014** — unmerged stack slots under Windows (closed).
- **rust-lang/rust#158231** — "SimplifyComparisonIntegral introduces access
  to a dead local variable" (closed; MIR-level instance of the
  dead-access/dead-observation family).
- **rust-lang/rust#161376** — `slice::element_offset` false positives from
  pointer-address comparison of separate allocations (open, 2026-08; direct
  same-family follow-up of #107975).
- **rust-lang/rust#127003** — "Add a test for #107975" (merged; records the
  current regression-test shape `a - b == 0`).
- **rust-lang/unsafe-code-guidelines#206** — "When are things guaranteed to
  have unique addresses?" (open). The address-uniqueness guarantee and its
  operational definition; ZSTs; constant promotion; provenance.
- **UCG#239** — "What are the exact semantics of pointer comparison?"
  (closed 2024; the central tracker for pointer equality: provenance,
  function/static addresses, and Eli Friedman's `icmp` quote).
- **UCG#129** — StorageDead/StorageLive semantics (closed; inlining
  argument; PR #126154).
- **UCG#15** — stable addresses for locals (open).
- **UCG#231** — optimisations based on lifetimes (closed).
- **UCG#205** — UB around raw pointer usage (closed; local addresses).
- **UCG#308** — temporary scopes/arenas (open).
- **UCG#312** — is the address of a local "on the stack"? (open; no
  guarantee; optimization rationale).
- **UCG#390** — "Unique reference pointer equality tests are not optimized"
  (open; `&mut` arguments are allowed to alias in LLVM's `noalias` model,
  which is why the `a_ptr == b_ptr` test cannot be folded).
- **UCG#507** — "LLVM integer/pointer casts are unreliable and observably
  disagree with the intended Rust semantics" (open; `ptrtoint`/`inttoptr`
  rounds trips being folded to null, i.e. the integer side must stay
  consistent).
- **UCG#522** — "What do we say about the equality of pointers in constants,
  vtables, and function pointers?" (open; the static/function-address
  analogue of the alloca-identity problem).
- **miri#49** — use `StorageLive`/`StorageDead` to allocate/deallocate stack
  memory (closed; the origin of Miri's operational model).
- **miri#552** — "Pointer comparison of live non-heap allocations is
  suspicious" (closed; the model question behind Miri's address assignment).
- **miri#3487** — "Sometimes reuse stack addresses" (open; why Miri currently
  never reuses stack addresses, and how reuse would interact with
  concurrency and weak memory).
- **miri#3450** — "Reusing allocation addresses should imply a
  happens-before relationship" (closed; address reuse as synchronization).
- Supplementary Rust discussions are digested in
  `work/deep-research/platforms/rust-community.md`: internals.rust-lang.org
  "Comparing dangling pointers" (2015), the r/rust thread on the segfault,
  the MIR storage-semantics PRs.

## 8.4 Other projects and languages

- **GCC PR 119472** — same miscompile class (reported by tmiasko, 2025; still
  NEW; workaround `-fstack-reuse=none`). <https://gcc.gnu.org/bugzilla/show_bug.cgi?id=119472>
- **GCC PR 93010** — the `u == v` vs `u - v` bug (referenced from #43687).
- **JuliaLang/julia#62369** — opt into StackColoring first-use semantics by
  emitting `lifetime.start` alone; frame sizes −46–67%; GC-frame caveat.
- **pgrx#1514** — real-world Rust/Postgres extension affected by the address
  inconsistency class (bounds-checking assertions; the evidence is in a PR
  review comment by workingjubilee).
- **C11 N1548 6.5.9p7 / C23 N3096 6.2.4p8** — pointer comparison and
  temporary-lifetime rules ("need not have a unique address").
- **C++20 [basic.stc]/4** — invalid pointer values at end of storage duration;
  "any other use … implementation-defined" — **superseded by CWG 2822**
  "Side-effect-free pointer zap" (accepted as a DR, 2024-03).
- **C++ CWG 1338** — storage returned by `new` is disjoint from other
  accessible objects (quoted in #21930).
- **C++ P1726R5** — "Pointer lifetime-end zap and provenance, too" (survey of
  algorithms that compare/hash pointers to lifetime-ended objects);
  **P2414R10** — atomics/volatile "prospective pointer values";
  **P3347R4** — tighten implementation-defined behavior for invalid
  pointers; **P3790R1** — `ptr_bits<T>` with a hash consistent with `<=>`.
- **C DR 260** — WG14 discussion of provenance vs. same-address,
  non-overlapping lifetimes.
- **WG14 N2676 / TS 6010** and the pointer-zap papers **N2369/N2443** —
  storage instances, `kill`, abstract addresses; normative/informative
  contradiction on comparisons of dead pointers.
- **OOPSLA 2018 paper 10.1145/3276495** — "Reconciling high-level
  optimizations and low-level code in LLVM" (two-block allocation model).
- **Language-level rules digest** with verbatim citations:
  `work/deep-research/platforms/language-rules.md`.

## 8.5 Discourse threads (LLVM)

The full digest with quotes is `work/deep-research/platforms/discourse-llvm.md`
— a *curated* selection of 52 threads out of 400+ search hits (see §8.8).
The most relevant threads (URLs `https://discourse.llvm.org/t/-/<id>`):

| id | Topic | Why it matters |
| --- | --- | --- |
| 25721 | Can simplifycfg kill lifetime intrinsics? (2012) | original semantics ("store of undef + a bit more"); author's disavowal |
| 24512 | StackColoring origin (2012) | marker-driven coloring; escaped allocas policy |
| 34243, 33018 | lifetime markers for temporaries (2014) | frontend bootstrap miscompiles; 32-byte threshold |
| 38305 | Comparing stack addresses and function args (2015) | unguessable allocas (D13358); consistency |
| 44430 | Well-formed lifetime.start/end (2017) | dominance/post-dominance proposals; "before" undefined |
| 41975 | Stop merging allocas in the inliner (2016) | marker mechanism replaces inliner hack |
| 50175 | Optimize placement of lifetime markers (2018) | reuse blocked by marker placement |
| 52381 | Avoiding alloca elision (2019) | alloca is abstract; may be registers/heap |
| 57244 | lifetime.start/end (2020-21) | the central semantics debate: A1/A2/A3, escapedness, zapping, canonical shapes |
| 56555 | lifetime_start/end consistency (2020) | path consistency rule; markers removable |
| 60477 | SafeStack coloring (2022) | PHI live-range miscompile; pass disabled 5 years |
| 72697 | MLIR lifetime annotations (2023) | "peek into the future"; memory-SSA/tokens; lifetime.new/delete |
| 78451, 68824 | coroutine frame selection (2023-24) | address stability across ranges; marker fickleness |
| 79212 | Force Stack Coloring conservative (2024) | frontend wants unique addresses; no way to express it |
| 81420 | Improvements to capture tracking (2024) | address capture vs provenance escape; `captures` |
| 83987 | Clarifying the semantics of ptrtoint (2025) | source RFC for `ptrtoaddr`; address vs provenance bits |
| 87005 | LifetimeMovePass RFC (2025) | full quote of #45725; "two categories" of bugs |
| 88931 | Probably miscompilation due to incorrect lifetime.start (2025) | nested markers for one alloca; no reference counting; verifier silent |
| 89645 | RFC: upstreaming an ub-aware interpreter (2025-26) | llubi; operational semantics as a development tool |
| 89969, 90027, 90106 | byte allocas, structured.alloca, parallel_alloca (2026) | new allocation forms shaped by #45725 |
| 90326 | noescape → captures(address) (2026) | object identity framing |
| 91675 | ScalarEvolution parses ptrtoint as ptrtoaddr (2026) | provenance loss on SCEV re-expansion |
| 91106 | Allocator Provenance Model (2026) | `address_unpredictable`/`alloc_disjoint` proposal; heap mirror |

## 8.6 Local code and history

Implementation sites (read in this checkout):

- `llvm/docs/LangRef.md` — `alloca`, Object Lifetime, Pointer Aliasing,
  Pointer Capture, `icmp`, `ptrtoint`, `ptrtoaddr`, lifetime intrinsics.
- `llvm/lib/IR/Verifier.cpp` — lifetime operand check (alloca/poison/
  structured.alloca).
- `llvm/lib/Analysis/InstructionSimplify.cpp` — `haveNonOverlappingStorage`,
  `computePointerICmp` (mostly around lines 2650–2900).
- `llvm/lib/Transforms/InstCombine/InstCombineCompares.cpp` —
  `foldAllocaCmp` (single-use rule, capture tracker).
- `llvm/lib/Transforms/InstCombine/InstCombineCalls.cpp` —
  `removeTriviallyEmptyRange` (empty-pair deletion, #131927).
- `llvm/lib/CodeGen/StackColoring.cpp` — the L1–L7 rule list, "Degenerate
  Slots", `ProtectFromEscapedAllocas`, `stackcoloring-lifetime-start-on-first-
  use` (default true), `exposesReturnsTwice` (#196542).
- `llvm/lib/Transforms/Scalar/DeadStoreElimination.cpp` — `lifetime.end` as
  memory terminator.
- `llvm/lib/Transforms/Scalar/MemCpyOptimizer.cpp` — lifetime extension.
- `llvm/lib/Transforms/Utils/PromoteMemoryToRegister.cpp` — `store undef`
  insertion (#191909).
- `llvm/lib/Transforms/Coroutines/CoroFrame.cpp`/`CoroSplit` — marker-based
  frame placement.
- `llvm/lib/Analysis/MemoryDependenceAnalysis.cpp` — lifetime clobber
  handling (#194940).
- `llvm/lib/CodeGen/MachineInstr.cpp` — `isSafeToMove` rejects
  `isLifetimeMarker()` (#211179).
- `clang/lib/CodeGen/CGDecl.cpp` — PR28267: no markers for `goto`-bypassed
  declarations.
- `llvm/tools/llubi/lib/Context.cpp` — provenance tracking in the new
  interpreter (freed/stack object provenance).

Commits of record (this checkout):

- `b3e2d3a638e9` (2013-02-01) — InstSimplify pointer comparison rewrite; the
  "different non-empty allocations … at the same time" comment and the tag
  idea.
- `879ad8fa9998` (2016-05-24, D18827) — StackColoring forward dataflow;
  first-use semantics.
- `c821ef451373` (2021-03-04, D94002) — LangRef lifetime semantics derived
  from StackColoring's comment.
- `9334ef98984f` (2025-09-11, #157852) — poison loads from dead stack objects.
- `09b08855698f` (2025-12-04, #163936) — icmp compares address bits.
- `3a4b351ba184` (2025-08-08, #139357) — `ptrtoaddr` introduction.
- `22e9024c9f37` (2025-01-13, #116990) — `captures` attribute.
- `647a5fcae7aa` (2026-07-23, #211179) — LIFETIME_* not safe to move.
- `6eb1fdf21e12` (2026-10-10, #230810) — llubi freed-provenance behavior.
- `efd053f8ef30` (#191909), `a9474191e059` (#135382), `84497c6f4f6c`
  (#104788), `fcf341d3ddfe` (#90265) — marker handling in
  PromoteMemToReg/SROA/SimplifyCFG/CoroSplit.

## 8.7 Platform digests (work/, gitignored)

- `work/deep-research/platforms/discourse-llvm.md` — LLVM Discourse (curated,
  52 threads, verbatim quotes, unresolved questions list).
- `work/deep-research/platforms/rust-community.md` — Rust Internals/users,
  UCG, Reddit, GCC Bugzilla.
- `work/deep-research/platforms/language-rules.md` — C99–C23, C++20/C++29
  drafts, WG14 TS 6010, Rust Reference/std/Miri, GCC, test corpora.
- `work/deep-research/platforms/zulip-llvm.md` — LLVM chat/mailing-list
  coverage. (There is no LLVM Zulip; real-time chat is Discord and is not
  publicly archived. The llvm-dev mailing lists were searched; the key thread
  is "lifetime.start/end", 2020-12→2021-02, containing Ralf Jung's
  monotonicity rule. Other relevant llvm-dev threads: "lifetime.start/end
  clarification" (2014-11), "RFC: We should stop merging allocas in the
  inliner" (2016-08), "alloca behavior in llvm IR" (2020-12).)
- `work/deep-research/notes/` — raw issue dumps (issue bodies + all issue
  comments) for every issue listed above.
- `work/deep-research/searches/` — saved GitHub search results.

## 8.8 Coverage method and limits

How the source graph was built:

- Starting from #45725, both directions were enumerated: (a) all
  `cross-referenced` timeline events of #45725 (18, all covered), and (b)
  GitHub searches `repo:<r> "45725" is:issue|is:pull-request` for
  llvm/llvm-project, rust-lang/rust, rust-lang/unsafe-code-guidelines,
  rust-lang/miri and gcc-mirror/gcc. The same was done for the four main
  follow-ups (#132085, #131927, #169361, rust#107975), which surfaced
  rust#161376 and rust#127003. Every referenced item is either covered here
  or explicitly judged irrelevant (e.g. `llvm/llvm-project#45070`, whose
  "45725" is Bugzilla bug 45725; `rust#46112`, etc.).
- GitHub search only finds text mentions; cross-repository links appear in
  the timeline only when the API is called with the `mockingbird-preview`
  media type. The dumps in `notes/` do not include PR *review* comments, so
  evidence that lives in review threads (e.g. pgrx#1514, parts of #149310
  and #143800) is quoted second-hand.
- Discourse was searched for `45725` and title fragments (0 direct hits; the
  issue is quoted by title/URL), and the digest is a curated subset: threads
  83987, 88931, 89645 and 91675 were added in the verification round.
- Miri's issue tracker was not part of the first round; four directly
  relevant issues (#49, #552, #3487, #3450) were added in the verification
  round.
- Rust Zulip is not publicly searchable; LLVM Discord history is not
  archived. Live `alive2.llvm.org` links are cited as reported (Alive2 is not
  built in this checkout).
- Known unresolved limits: the Rust opsem discussions that took place only on
  Zulip, any private/paywalled material, and review-comment-only evidence
  on PRs.
