# 08 — Source Index

Everything read or consulted for this dossier, with one-line relevance notes.
`work/deep-research/notes/` contains the raw dumps of the GitHub issues/PRs;
`work/deep-research/platforms/` contains the platform digests (both under the
gitignored `work/` directory).

## 8.1 Core LLVM issue

- **#45725** — "incorrect transformation around icmp: unclear semantics of
  'lifetime' intrinsics leads to miscompilation" (RalfJung, 2020-06-18; 37
  comments; state open; also Bugzilla 46380 / `llvm-bugzilla-archive#46380`).
  The canonical issue: `@compare` reproducer; Alive2/Miri semantics exchange;
  efriedma's requirement list and malloc/free-style design sketch; nikic's
  instability counterexample and "explicit distinct address marker"; tmiasko's
  marker-insertion proposal; the "folding and coalescing must be consistent"
  criterion. <https://github.com/llvm/llvm-project/issues/45725>

## 8.2 LLVM issues and PRs (by topic)

### Miscompilations and semantic defects

- **#131927** — InstCombine removes empty lifetime ranges, changing behavior.
  Open. <https://github.com/llvm/llvm-project/issues/131927>
- **#132085** — StackColoring merges overlapping escaped lifetimes
  (`lifetime-start-on-first-use`); `icmp` returns 1 and stores clobber live
  storage. Open. <https://github.com/llvm/llvm-project/issues/132085>
- **#169361** — behavior of lifetime intrinsics depends on never-executed
  code. Open. <https://github.com/llvm/llvm-project/issues/169361>
- **#16467** — StackColoring wrongly merges slots because
  `GetUnderlyingObjects` hides markers (2013). Open.
  <https://github.com/llvm/llvm-project/issues/16467>
- **#34450** — `foldAllocaCmp` does not check loops ("compare against all
  addresses"); the single-use consistency proxy. Open.
  <https://github.com/llvm/llvm-project/issues/34450>
- **#43687** — `u == v` false while `u - v == 0` (saved bits of dead locals).
  Open. <https://github.com/llvm/llvm-project/issues/43687>
- **#51838** — LICM hoists/sinks memory accesses out of dead stack objects.
  Open. <https://github.com/llvm/llvm-project/issues/51838>
- **#54002** — instsimplify picks a malloc address inconsistently. Open (with
  the InstSimplify FIXME). <https://github.com/llvm/llvm-project/issues/54002>
- **#57725** — stack-coloring merges slots whose addresses are `ptrtoint`ed
  and compared. Open. <https://github.com/llvm/llvm-project/issues/57725>
- **#95630** — StackColoring merges a captured alloca after
  `lifetime.end`; closed as duplicate of #45725.
  <https://github.com/llvm/llvm-project/issues/95630>
- **#99887** — DSE + StackColoring remap a compared address (SystemZ). Open.
  <https://github.com/llvm/llvm-project/issues/99887>
- **#126252** — StackColoring marks a slot dead while its address is used in a
  comparison. Open. <https://github.com/llvm/llvm-project/issues/126252>
- **#46103** — StackColoring mutates IR after the frozen phase, producing
  invalid IR. Open. <https://github.com/llvm/llvm-project/issues/46103>
- **#13879** — miscompiled one-past-the-end pointer comparison (closed).
  <https://github.com/llvm/llvm-project/issues/13879>
- **#21930** — comparison between `new` pointer and stack address not
  optimized away (closed 2014; origin of the `noalias`-return reasoning).
  <https://github.com/llvm/llvm-project/issues/21930>
- **#37090** — struct return miscompilation with escaped address (closed).
  <https://github.com/llvm/llvm-project/issues/37090>
- **#60696** — "Miscompilation: Equal pointers compare as inequal" (closed).
  <https://github.com/llvm/llvm-project/issues/60696>
- **#141892** — SimplifyCFG speculates a load of a dead object (closed;
  fixed by `#157852`'s poison rule).
  <https://github.com/llvm/llvm-project/issues/141892>
- **#132952**, **#194940** — GVN hoists loads above `lifetime.start`
  (open/fixed; MemoryDependenceAnalysis must treat markers as clobbers).
- **#151785**, **#167733** — GVN/JumpThreading produce non-alloca lifetime
  operands after `#149310` (closed; markers are dropped/rewritten).
- **#66403** — invalid lifetime intrinsic after MemCpyOpt (open).
- **#104776** — SelectionDAG mishandles lifetimes with multiple objects (the
  select/phi case that motivated `#149310`).
- **#88806**, **#86580** — coroutine frame placement depends on
  `lifetime.end` presence (closed; frame-size bug).
- **#87446**, **#39573**, **#43598** — stack frame bloat; missing lifetime
  markers for temporaries. Open.
- **#53978** — missed optimization due to `lifetime.end` placement. Open.
- **#47253** — NPM inliner no longer does alloca merging (closed).
- **#109204** — "Improve stack slot reuse" (coordinates the effort: root
  causes, temporaries, merging the two coloring passes). Open.
- **#143800** — new StackColoring algorithm prototype (open; efriedma's
  lifetime-issues question in review).
- **#68746**, **#68747** — clang emits no lifetime markers for compound
  literals/returned aggregates (open/closed).
- **#31446** — lifetime issue with a const reference to a temporary (closed).
- **#28641** — C allows jumping over `lifetime.start` (closed; control
  dependence without control flow).
- **#10493** — mem2reg/SROA blocked by lifetime markers (closed 2011).
- **#3733** — the original stack-slot-sharing request (closed 2017).
- **#43598** — C++ temporaries/coroutines stack bloat (open).
- **#71416** (Rust) — unsized locals alignment: lifetimes on a GEP of an
  alloca.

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
  coloring; consequences for sanitizers and GVN.
- **#163936** — `[LangRef] Specify icmp on pointers to only compare address`
  (merged 2025-12; `ptrtoaddr` semantics).
- **#139357** — `[IR] Introduce the ptrtoaddr instruction` (merged 2025-08;
  RFC "Clarifying the semantics of ptrtoint", Discourse 83987).
- **#116990** — `[IR] Introduce captures attribute` (merged 2025-01;
  address capture vs provenance escape; RFC Discourse 81420).
- **#160913** — `!captures` metadata (merged 2025/2026).
- **#211179** — `[CodeGen] Mark LIFETIME_START/END as not safe to move`
  (merged 2026-07; EarlyMachineLICM hoisted markers).
- **#186811** — `[IR] Add @llvm.structured.alloca` (merged 2026-03; opaque
  physical layout; lifetime intrinsics explicitly allowed; RFC Discourse
  90027).
- **#67526** — NOT the captures attribute (an unrelated MLIR NVGPU rename);
  noted to prevent a propagated misattribution. The captures attribute is
  #116990.

### Bugzilla archive (transferred issues)

- **llvm-bugzilla-archive#46380** — same text as #45725; contains the Alive2
  semantics comments (aqjune) quoted in rust#42371.
- **llvm-bugzilla-archive#47090** / **llvm/llvm-project#46434** — `icmp`
  gives inconsistent results for unnamed functions (closed; fixed in Oct 2020
  by enforcing a consistent merge choice for `unnamed_addr`).
- **llvm-bugzilla-archive#52570** / **llvm/llvm-project#51912** — invalid
  codegen comparing a one-past-the-end pointer and then dereferencing it
  (open); the C11 adjacency rule vs. LLVM provenance.

## 8.3 Rust

- **rust-lang/rust#107975** — "Miscompilation: Equal pointers comparing as
  unequal" (open, `I-unsound`, `P-high`). The central Rust tracking issue:
  safe-code segfault, black_box sensitivity, nikic's analysis, tmiasko's
  #132085 reproducer, #141021 reference.
  <https://github.com/rust-lang/rust/issues/107975>
- **rust-lang/rust#42371** — "Semantics of StorageLive in loops" (closed).
  Redundant `lifetime.start` behavior; Miri/Alive2 storage models; the
  StackColoring comment quote.
- **rust-lang/rust#61849** — "Recycle storage after move" (open).
  `StorageRefresh`; address change after re-initialization; ASan
  use-after-move; "degenerate" slot note.
- **rust-lang/rust#68622** — StorageLive/StorageDead may be unnecessary (open).
- **rust-lang/rust#21786** — "Revise usage of LLVM lifetime intrinsics"
  (closed 2025). Short lifetimes block memcpy/black_box optimizations;
  MemCpyOpt now extends lifetimes.
- **rust-lang/rust#35171** — LLVM lifetime intrinsics and MIR (closed).
- **rust-lang/rust#130388** — comparing against all addresses returns false
  (open, P-low; LLVM #34450 family).
- **rust-lang/rust#141021** — equal `u64`s compare unequal (closed; #107975
  manifestation).
- **rust-lang/rust#116913** — incorrect integer comparison in release build
  (closed; same family).
- **rust-lang/rust#126154** — StorageLive refresh semantics (merged; UCG#129
  resolution).
- **rust-lang/rust#98896**, **#99160** — StorageDead dominance, StorageLive
  on live locals (closed).
- **rust-lang/rust#132014** — unmerged stack slots under Windows (closed;
  Rust-side stack reuse).
- **rust-lang/unsafe-code-guidelines#206** — "When are things guaranteed to
  have unique addresses?" (open). The address-uniqueness guarantee and its
  operational definition; ZSTs; constant promotion; provenance.
- **UCG#129** — StorageDead/StorageLive semantics (closed; inlining argument;
  PR #126154).
- **UCG#15** — stable addresses for locals (open).
- **UCG#231** — optimisations based on lifetimes (closed).
- **UCG#205** — UB around raw pointer usage (closed; local addresses).
- **UCG#308** — temporary scopes/arenas (open; how Rust defines storage
  ordering).
- **UCG#312** — is the address of a local "on the stack"? (open; no
  guarantee; optimization rationale).
- Supplementary Rust discussions collected by the platform digest
  (work/deep-research/platforms/rust-community.md): internals.rust-lang.org
  "Comparing dangling pointers" (2015), the r/rust thread on the segfault,
  Rust Zulip (not publicly searchable), the MIR storage-semantics PRs.

## 8.4 Other projects and languages

- **GCC PR 119472** — same miscompile class (reported by tmiasko, 2025; still
  NEW; workaround `-fstack-reuse=none`; "Borderly wrong-code only" comment on
  the duplicate PR 120688). <https://gcc.gnu.org/bugzilla/show_bug.cgi?id=119472>
- **GCC PR 93010** — the `u == v` vs `u - v` bug (referenced from #43687).
- **JuliaLang/julia#62369** — opt into StackColoring first-use semantics by
  emitting `lifetime.start` alone; frame sizes −46–67%; GC-frame caveat.
- **pgrx#1514** — real-world Rust/Postgres extension affected by the address
  inconsistency class (bounds-checking assertions).
- **C11 N1548 6.5.9p7 / C23 N3096 6.2.4p8** — pointer comparison and
  temporary-lifetime rules ("need not have a unique address").
- **C++20 [basic.stc]/4** — invalid pointer values at end of storage duration;
  "any other use … implementation-defined" — **superseded by CWG 2822**
  "Side-effect-free pointer zap" (accepted as a DR, 2024-03): contextual
  validity in [basic.compound]/6; invalid-pointer indirection UB, boolean/
  relational/equality operations implementation-defined.
- **C++ CWG 1338** — storage returned by `new` is disjoint from other
  accessible objects (quoted in #21930).
- **C++ P1726R5** — "Pointer lifetime-end zap and provenance, too" (the
  best survey of which algorithms depend on comparing/hashing pointers to
  lifetime-ended objects); **P2414R10** — atomics/volatile "prospective
  pointer values" for invalid pointers (reported voted into C++29);
  **P3347R4** — tighten implementation-defined behavior for invalid
  pointers; **P3790R1** — `ptr_bits<T>` bag-of-bits pointer class with
  hash consistent with `<=>`. Direction: stable value representations,
  address-based equality for live objects.
- **C DR 260** — the WG14 discussion of provenance vs. same-address,
  non-overlapping lifetimes.
- **WG14 N2676 / TS 6010** ("A Provenance-aware Memory Object Model for C")
  and the pointer-zap papers **N2369/N2443** — storage instances, `kill`,
  abstract addresses; normative/informative contradiction on comparisons of
  dead pointers. (The earlier line in this file that called N2676 "the zap
  paper" was wrong; corrected here.) A validated test corpus for the model
  exists (Cerberus PNVI* tests, N2676 §A.7).
- **OOPSLA 2018 paper 10.1145/3276495** — "Reconciling high-level
  optimizations and low-level code in LLVM" (the two-block allocation model
  quoted in Discourse t/57244).
- **Language-level rules digest** with verbatim citations:
  `work/deep-research/platforms/language-rules.md` (C99/C11/C17/C23, C++20/
  C++29 drafts, WG14 TS, Rust Reference/std/Miri, GCC, test corpora).

## 8.5 Discourse threads (LLVM)

Full digest with quotes: `work/deep-research/platforms/discourse-llvm.md`.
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
| 87005 | LifetimeMovePass RFC (2025) | full quote of #45725; "two categories" of bugs |
| 89969, 90027, 90106 | byte allocas, structured.alloca, parallel_alloca (2026) | new allocation forms shaped by #45725 |
| 90326 | noescape → captures(address) (2026) | object identity framing |
| 91106 | Allocator Provenance Model (2026) | `address_unpredictable`/`alloc_disjoint`; heap mirror |

## 8.6 Local code and history

Implementation sites (read in this checkout):

- `llvm/docs/LangRef.md` — `alloca`, Object Lifetime, Pointer Aliasing,
  Pointer Capture, `icmp`, `ptrtoint`, `ptrtoaddr`, lifetime intrinsics.
- `llvm/lib/IR/Verifier.cpp` — lifetime operand check (alloca/poison/
  structured.alloca).
- `llvm/lib/Analysis/InstructionSimplify.cpp` — `haveNonOverlappingStorage`,
  `computePointerICmp` (mostly around lines 2650–2900).
- `llvm/lib/Transforms/InstCombine/InstCombineCompares.cpp` —
  `foldAllocaCmp` (single-use rule).
- `llvm/lib/CodeGen/StackColoring.cpp` — the L1–L7 rule list, "Degenerate
  Slots", `ProtectFromEscapedAllocas`, `stackcoloring-lifetime-start-on-first-
  use` (default true).
- `llvm/lib/Transforms/Scalar/DeadStoreElimination.cpp` — `lifetime.end` as
  memory terminator.
- `llvm/lib/Transforms/Scalar/MemCpyOptimizer.cpp` — lifetime extension.
- `llvm/lib/Transforms/Utils/PromoteMemoryToReg.cpp` — `store undef` insertion.
- `llvm/lib/Transforms/Coroutines/CoroFrame.cpp`/`CoroSplit` — marker-based
  frame placement.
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

- `work/deep-research/platforms/discourse-llvm.md` — LLVM Discourse (48
  threads, verbatim quotes, unresolved questions list).
- `work/deep-research/platforms/rust-community.md` — Rust Internals/users,
  UCG, Reddit, GCC Bugzilla.
- `work/deep-research/platforms/language-rules.md` — C99–C23, C++20/C++29
  drafts, WG14 TS 6010, Rust Reference/std/Miri, GCC, test corpora.
- `work/deep-research/platforms/zulip-llvm.md` — LLVM chat/mailing-list
  coverage. (There is no LLVM Zulip; real-time chat is Discord and is not
  publicly archived. The llvm-dev mailing lists were searched; the key thread
  is "lifetime.start/end", 2020-12→2021-02, the mailing-list companion of
  Discourse t/57244, containing Ralf Jung's monotonicity rule quoted in `04`.
  Other relevant llvm-dev threads: "lifetime.start/end clarification"
  (2014-11, the #28641 case), "RFC: We should stop merging allocas in the
  inliner" (2016-08), "alloca behavior in llvm IR" (2020-12).)
- `work/deep-research/notes/` — raw issue dumps (issue bodies + all comments)
  for every issue listed above.
- `work/deep-research/searches/` — saved GitHub search results.
