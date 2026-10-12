# 02 — Semantics: Status Quo (as of October 2026)

This document records what LLVM *actually says* and *actually does* today. All
file/line references are to this checkout (LLVM 24.0.0git main, October 2026). Where a
behavior was recently changed, the PR and date are given, because the churn is
itself evidence that the semantics are unresolved.

## 2.1 LangRef

### `alloca` (`llvm/docs/LangRef.md`, "alloca" instruction)

- "Memory is allocated; a pointer is returned. The allocated memory is
  uninitialized… `alloca`'d memory is automatically released when the function
  returns."
- "Allocating zero bytes is legal, but the returned pointer may not be unique."
- "If the returned pointer is used by `llvm.lifetime.start`, the returned
  object is initially dead."
- There is **no** statement that distinct (non-zero-size) allocas have distinct
  addresses, and **no** statement about when addresses may be reused. (The
  zero-size sentence is the only hint, and it implies the general rule by
  contrast without stating it.)

### Object Lifetime (`objectlifetime`)

- "A lifetime of an allocated object is a property that decides its
  accessibility. Unless stated otherwise, an allocated object is alive since
  its allocation, and dead after its deallocation. It is undefined behavior to
  access an allocated object that isn't alive, but operations that don't
  dereference it such as `getelementptr`, `ptrtoint` and `icmp` return a valid
  result. This explains code motion of these instructions across operations
  that impact the object's lifetime."
- "As an exception to the above, loading from a stack object outside its
  lifetime is not undefined behavior and returns a poison value instead.
  Storing to it is still undefined behavior." — added by nikic, Sep 2025,
  `#157852`, "[LangRef] Specify that load of alloca outside lifetime is
  poison". Commit message rationale: "(in bounds) loads from allocas [are]
  always speculatable, without taking lifetimes into account. This means that
  such loads cannot be immediate UB. … Due to stack coloring, such a load may
  end up loading from a different alloca, but that's compatible with poison.
  Stores are still UB, but that's a much more narrow problem (I think the only
  transform violating that part is store scalar promotion in LICM)."
  Note the two consequences recorded in the review comments (#194940): the
  sanitizer instrumentation (memtag/HWASan) that traps such loads is formally
  *incorrect* under this spec, and GVN hoisting a load above `lifetime.start`
  is a bug precisely because it converts poison into a real load.

### `llvm.lifetime.start` / `llvm.lifetime.end`

Current text (2026):

- Argument: "either a `poison` value or an SSA variable whose defining
  instruction is `alloca` or a call of the `llvm.structured.alloca`
  intrinsics. Otherwise, the IR is considered ill-formed." (`captures(none)`;
  the poison option exists so DCE can replace a deleted alloca without
  creating invalid IR).
- `lifetime.start`: "the stack-allocated object that `ptr` points to is
  initially marked as dead. After `llvm.lifetime.start`, the stack object is
  marked as alive and has an uninitialized value. Calling
  `llvm.lifetime.start` when the stack object is already alive just resets its
  contents to be uninitialized."
- "The stack object is marked as dead again when either `llvm.lifetime.end` …
  is executed or the function returns. After `llvm.lifetime.end` is called,
  `llvm.lifetime.start` … can be called again. The second
  `llvm.lifetime.start` call marks the object as alive, but it does not change
  the address of the object."
- `lifetime.end`: becomes dead after the call; "Calling
  `llvm.lifetime.end` on an already dead alloca … is no-op."
- **Not specified**: whether the markers must be balanced, nested, or ordered;
  what happens if an access happens between two markers vs. outside them;
  whether a pointer may be used for `icmp` after the end; whether a *second*
  live period of the same alloca may have a different address (LangRef says it
  does not change the address, but Miri's model allows a new address, and
  `StorageRefresh` discussions in Rust assume a refresh may change it); how
  the markers interact with inlining/EH; and whether any of this is
  verifiable.

The LangRef lifetime semantics was substantially written in 2021 by
aqjune/nunoplopes ("[LangRef] Make lifetime intrinsic's semantics consistent
with StackColoring's comment", D94002, commit `c821ef451373`) — i.e. the
documentation was reverse-engineered from the backend pass, not the other way
around.

### `icmp`

- "If the operands are pointer typed, the address bits of the pointers are
  compared as if they were integers. Non-address bits or external state are
  not compared. That is, `icmp` on pointers is equivalent to `icmp` on the
  `ptrtoaddr` of the pointers."
  — wording from `#163936` (nikic, Dec 2025), motivated by CHERI/AMDGPU fat
  pointers and by making "LLVM can only reason about the address bits"
  explicit. Before this, the text said "the pointer values are compared as if
  they were integers" (Eli Friedman's formulation from #33896: "icmp is
  defined to just take the raw pointer bits as an integer. … If some transform
  isn't consistent with this, please file a bug."). The change did **not**
  address alloca identity or address reuse.
- `ptrtoaddr` was introduced Aug 2025 (`#139357`, RFC "Clarifying the
  semantics of `ptrtoint`", discourse 83987): like `ptrtoint` but does not
  capture provenance and uses only the low index-width bits.
- Relational comparison (`ult` etc.) of pointers is defined on addresses; the
  compiler may not assume anything about the *relative order* of distinct
  allocations unless it knows the frame layout.

### Pointer Aliasing / Pointer Capture

- Aliasing (`based on`) constrains *memory accesses*: "Any memory access must
  be done through a pointer value associated with an address range of the
  memory access, otherwise the behavior is undefined." `inttoptr`-derived
  pointers are "based on" all pointers contributing to the computation; a
  "pointer value returned from a function not defined within LLVM" may be
  "associated with address ranges allocated through mechanisms other than
  those provided by LLVM", and "such ranges shall not overlap with any ranges
  of addresses allocated by mechanisms provided by LLVM."
- The "Pointer Capture" section (new in 2025, `captures` attribute `#116990`)
  distinguishes *address* capture from *provenance* capture; `ptrtoint`
  captures address and provenance, `ptrtoaddr` captures only the address.
  These rules are about call boundaries, and again do not define address
  identity.
- Consequence: the aliasing model is compatible with two allocas having the
  same address as long as accesses are consistent — but `icmp`/`ptrtoint` are
  outside the aliasing model, so the model neither requires nor forbids the
  InstSimplify fold.

### Globals and other allocations

- `unnamed_addr` allows merging identical globals; merging is a one-way
  transform ("you can merge two globals into one global, but you can't split
  one global into two", efriedma in #45725). This is the working analogue of
  the "may or may not compare equal, consistently" semantics that the alloca
  side lacks.
- Function pointers to `unnamed_addr` functions: same story (bz47090).
- `malloc`-family results: LangRef/`InstSimplify` fold comparisons of
  unescaped `malloc` results against other values to false (`isAllocLikeFn`,
  `isAllocDisjoint`), with a known unsoundness (#54002: the fold is
  inconsistent with a second comparison invisible to the pass; see §2.4).
- By-value arguments (`byval`) are modeled as copies of caller storage that is
  disjoint from allocas/globals (`isAllocDisjoint`). They are a recurring
  source of confusion in the issue threads because they behave like allocas
  but are not `alloca`s.

## 2.2 Verifier

- `llvm/lib/IR/Verifier.cpp` only checks the operand shape:
  `llvm.lifetime.start/end can only be used on alloca or poison` (with
  `structured.alloca` calls additionally allowed since `#186811`).
- There is **no** check that:
  - the same alloca's markers are balanced or nested;
  - `lifetime.start` dominates its uses;
  - `lifetime.end` is on a path after the corresponding `start`;
  - markers are not inside loops that execute them multiple times;
  - the alloca is static/entry-block;
  - a `lifetime.end` is not followed by uses of the alloca (it is legal to
    use the pointer for `icmp`/`getelementptr` afterwards).
- All verifier-enforceable invariants of the current model are therefore of
  the weakest kind: all the meaningful properties are conventions that passes
  must independently preserve.
- A first-hand frontend case is Discourse t/88931 (Nov 2025): a compiler
  emitted *nested* `lifetime.start` calls for the same alloca (the pattern was
  produced by optimization of valid input); the reply (jrtc27) is that there
  is no reference counting — the first `end` takes effect, and the access
  after the inner end is UB — while `LLVMVerifyModule` reports nothing. The
  author had "not been able to find strict definitions about
  `lifetime.start/end` usage restrictions".

## 2.3 What the passes assume (the actual semantics)

### 2.3.1 InstSimplify / InstCombine — "distinct allocas are unequal"

- `haveNonOverlappingStorage()` (InstructionSimplify.cpp): two `alloca`s,
  alloca-vs-global, `byval` argv vs alloca, `dereferenceable` arg vs alloca,
  are considered non-overlapping storage, with no lifetime check whatsoever.
  The comment acknowledges two allocas "may have the same address" if a
  `stackrestore` intervenes, but keeps the assumption "for now", and even
  sketches (2013 text!) the solution that nikic later proposes: "a new kind of
  instruction kind specifically for static allocas".
  The fold that consumes the predicate (`computePointerICmp`) additionally
  requires known non-zero object sizes and constant offsets whose distance is
  smaller than the object size: zero-sized allocas and offsets beyond the
  object size do not fold, while escape and lifetimes are never consulted.
- `foldAllocaCmp()` (InstCombine): if an alloca does not escape except through
  equality comparisons, each such comparison that uses the alloca in only one
  operand is folded to "not equal"; comparisons of two offsets of the alloca
  are ignored; the gate is a `CaptureTracker`, so any non-`icmp` use disables
  the fold. Folding *all* of them at once is the consistency strategy: the
  pass collects every equality comparison and rewrites them together ("we
  only fold when … keeping the act consistent", since f1f36517b7c6 in 2015;
  generalized to multiple comparisons by nikic in 2023, D144492).
  #34450 attacks this: a single syntactic use can execute many times (loop) or
  compare against many values; the consistency argument only works for
  straight-line single-evaluation code. (The known reproducer stopped
  reproducing by accident in clang 20; nikic confirmed on the issue that it is
  "accidental. The loop gets optimized away entirely before we even get to
  this optimization" — Sep 2026.)
- `computePointerICmp()`: folds equality/unsigned comparisons of pointers with
  constant offsets, distinct noalias-call vs disjoint storage, and unescaped
  allocation vs unknown value (`isAllocLikeFn` + capture check). The latter
  carries an explicit FIXME referencing #54002: the fold is only valid if *all*
  observations of that address agree, which a local simplification cannot
  guarantee.
- The whole family is justified by the (unwritten) rule "different non-empty
  allocations that exist at the same time have different addresses (if the
  program can tell)". "If the program can tell" is doing all the work, and no
  pass can compute it.

### 2.3.2 StackColoring — "lifetimes decide address reuse"

`llvm/lib/CodeGen/StackColoring.cpp` is the authoritative (de facto)
semantics of the lifetime markers. Its own rule list:

> L1) at start, each stack-slot is marked as out-of-scope, unless no lifetime
> intrinsic refers to that stack slot, in which case it is marked as in-scope.
> L2) on a `lifetime.start`, a stack slot is marked as in-scope and the stack
> slot is overwritten with `undef`.
> L3) on a `lifetime.end`, a stack slot is marked as out-of-scope.
> L4) on function exit, all stack slots are marked as out-of-scope.
> L5) `lifetime.end` is a no-op when called on a slot that is already
> out-of-scope.
> L6) memory accesses to out-of-scope stack slots are UB.
> L7) when a stack-slot is marked as out-of-scope, all pointers to it are
> invalidated, unless the slot is "degenerate". This is used to justify not
> marking slots as in-use until the pointer to them is used, but feels a bit
> hacky in the presence of things like LICM.

Implementation facts that matter for semantics:

- `stackcoloring-lifetime-start-on-first-use` defaults to **true**: the live
  range starts at the first *use* of the slot, not at `lifetime.start`
  (D18827, Than McIntosh, 2016: "Treat lifetimes as starting when there is a
  first reference to the stack slot … so as to increase the number of stack
  variables we can overlap").
- A slot with more than one `start`/`end` pair ("degenerate") is treated
  conservatively: its live range starts at `lifetime.start`, not at first use.
  This means *adding* lifetime markers can make reuse *worse* (tmiasko, in
  rust#61849: "If an alloca is used with more than a single pair of lifetime
  intrinsics, the alloca is considered to be 'degenerate' …").
- Slots whose address escapes are *still* merged; `ProtectFromEscapedAllocas`
  (off by default) exists to detect and skip pathological cases
  (`#126252`, #51838). The comment says the option "is treated as overriding
  LifetimeStartOnFirstUse below", i.e. the maintained configuration is
  "reuse even escaped slots".
- Markers are matched to allocas in `SelectionDAGBuilder` via
  `GetUnderlyingObjects()`, which has a lookup-depth limit; deeply nested
  casts silently drop markers. Since ignoring a *subset* of markers is unsafe
  (a start can cancel an end), this is a correctness hole, not just a missed
  optimization (#16467, 2013).
- Since Jul 2026 the backend marks `LIFETIME_START`/`LIFETIME_END` machine
  instructions as "not safe to move" (`#211179`) after EarlyMachineLICM hoisted
  them and caused miscompiles. The fact that ordinary scheduling had to be
  taught that marker *positions* are semantic is another indicator that the
  markers carry meaning that the IR-level model does not express.
- The pass's own documentation (the L1–L7 list plus the "Degenerate Slots"
  discussion) admits that hoisted GEPs/uses can extend a slot's live range, and
  that the reaction is to be conservative for that slot — a heuristic, not a
  semantics.

### 2.3.3 Middle-end passes that consume or move across lifetimes

- **DSE** treats `lifetime.end` as a "memory terminator" like `free`
  (`DSEState::isMemTerminatorInst` / `getLocForTerminator`): stores to the
  object before the terminator and not read after it are dead. This is one of
  the main *benefits* of the markers.
- **MemCpyOpt** extends an allocation's lifetime to enable
  memcpy/memset elimination (`llvm/lib/Transforms/Scalar/MemCpyOptimizer.cpp`
  manipulates lifetime markers; see rust#21786 for a resolved case:
  "LLVM MemCpyOpt was taught to extend allocation lifetime when necessary to
  perform optimization").
- **SROA** promotes alloca subobjects across lifetimes; load-only promotion
  has special lifetime handling (`#135382`).
- **PromoteMemToReg** inserts a `store undef` when it removes lifetime markers
  (`#191909`), because a `lifetime.start` is also a kill of the previous
  contents.
- **Coroutine splitting** uses the presence of `lifetime.end` to decide
  whether an alloca can live on the stack or must go into the coroutine frame
  (`#88806`, `CoroSplit`), i.e. lifetime markers are function-splitting hints
  with ABI-visible consequences.
- **Sanitizers** (ASan use-after-scope, HWASan/memtag stack, MSan) interpret
  the marker regions as poison/unpoison ranges; the `#157852` poison
  semantics discussion shows the instrumentation is not derivable from the
  current LangRef (`#194940` comments: a trapping load of a dead alloca is
  "formally incorrect" if the spec says poison; the trap is only implementable
  if you accept an additional convention).
- **LICM** scalar promotion of stores across `lifetime.end` is documented by
  nikic as the remaining transform violating the "stores are UB" rule
  (#51838, #157852). In this checkout a simple construction with markers
  around the loop body is *not* promoted (the markers alias the alloca and
  block LICM); the item is a specification gap rather than a reproduced
  miscompile (see `03` C4).
- **GVN/PRE** used to hoist loads of allocas above `lifetime.start`
  (#194940, #132952) — acknowledged bug after `#157852` changed the spec;
  fixed by teaching MemoryDependenceAnalysis that the markers are clobbers
  ("We shouldn't be ignoring PartialAlias/MayAlias lifetime intrinsics here",
  nikic on #194940); it no longer hoists in this checkout.
- **SimplifyCFG** speculates loads out of `lifetime.end` regions (#141892).
- **JumpThreading** used to turn a lifetime operand into a PHI, which the
  verifier rejects after `#149310` (`#167733`); such pass-order bugs were
  fixed by *dropping* the marker (`#160640` pattern), as is the GVN operand
  rewrite to a different alloca (`#151785`).
  The pattern remains the general escape hatch: passes that cannot preserve
  the operand shape simply delete the annotation.
- **The inliner** adds marker pairs around inlined allocas that had no markers
  of their own: one start but one end *per exit path*, i.e. marker
  multiplicity is normal, and a slot with
  more than one pair becomes "degenerate"/conservative in StackColoring
  (see 2.3.2).
- **InstCombine** deletes empty `start`/`end` pairs for *captured* allocas,
  which changes observable behavior (#131927, and nikic's analysis linked
  there).

### 2.3.4 Address identity for other kinds of objects

- Globals: `unnamed_addr` mergeable (explicitly one-way); non-`unnamed_addr`
  must stay distinct.
- Function pointers: `unnamed_addr` functions may or may not be merged, but
  the choice must be consistent within an execution (bz47090); InstCombine's
  handling of `icmp` of `unnamed_addr` candidates is careful because of this.
- `malloc`: unescaped results are assumed not to equal other values, with the
  #54002 caveat that a *consistent* choice must be made for all comparisons;
  the current implementation can contradict a comparison in another function
  or after a barrier.
- `inttoptr` of constants: the LangRef pointer-aliasing rules say such a value
  "may be associated with address ranges allocated through mechanisms other
  than those provided by LLVM" and must not overlap LLVM-allocated ranges —
  this is the hook used to justify folding unescaped allocations vs. guessed
  addresses, and it is why #34450's "compare against all addresses" program is
  a problem: the model needs the address to be *choosable* but *consistent*.

## 2.4 The formal models (Alive2 and Miri) disagree with each other and with the backend

These two models document the community debate; neither is the project's
authority. The authoritative implementation target is `llubi` (§2.5).

**Alive2** (aqjune, from the bz46380 discussion, quoted in rust#42371 and
#45725 comment 10; Alive2 source changed over time):

- If an `alloca` has *any* `lifetime` intrinsic uses, it is truly allocated at
  `lifetime.start`; before that it has a block id but occupies no space, and
  access is UB. Without markers, it is allocated at the definition.
- A second `lifetime.start` does not reallocate the block; "In summary, p's
  integer addresses/alignment is fixed at definition, but it is simply updated
  as usable/unusable at lifetime.start/end."
- Two *live* local blocks never have overlapping addresses.
- Consequently, for allocations whose lifetimes do not overlap, a pointer
  comparison "may return either true or false non-deterministically (depending
  on where the 2nd alloca ends up). If you check, Alive2 is ok with optimizing
  that function to either return true or false." (nunoplopes, #45725 comment 6)
- nikic's stance on Alive2 in this area: "I would not blindly trust alive2
  output. I've encountered many bugs it has in this particular area."
  (#132085 comments)

**Miri** (Rust's operational semantics interpreter; RalfJung):

- Each `StorageLive` creates a fresh allocation (fresh block id and address);
  `StorageDead` invalidates pointers to it. So a local that becomes live twice
  may have *different* addresses in its two live periods, unlike Alive2's
  alloca model.
- "Each new lifetime.start generates a fresh block ID. This models that we
  want pointers to be invalidated when the lifetime of a local ends, even if
  the same local becomes live again later." (#45725 comment 8)
- Pointer comparison in Miri compares addresses and ignores provenance
  (RalfJung, rust#107975: "the desired semantics is that `==` ignores
  provenance. … it should return true if the pointers indeed have equal
  addresses."), and Miri's allocation never overlaps a live allocation.

**LLVM backend** (StackColoring): reuse is decided by *use intervals with
first-use extension*, not by marker intervals; escaped allocas are merged;
"overlapping" marker regions can still be merged (#132085), and the slot can
be written by another live object's stores (#132085 comment, "store volatile
i32 42" reproducer). So the backend implements neither model faithfully.

Additionally, **GCC** implements the same class of behavior (PR 119472, still
open; workaround `-fstack-reuse=none`), so this is not an LLVM-only artifact —
it is what a straightforward implementation of "reuse dead locals' storage"
plus "live locals are distinct" yields.

## 2.5 llubi — the executable implementation target

`llubi` (`llvm/tools/llubi`, the in-tree interpreter) is the project's
implementation target for the semantics. What it implements today (this
checkout):

- Instruction-level pointer provenance: `ptrtoint` captures and exposes the
  pointer's provenance (`Context::exposeProvenance`); `inttoptr` produces a
  wildcard provenance that is resolved against a snapshot of the exposed
  provenances (a use is UB if no exposed provenance allows it);
  `getelementptr` propagates provenance without exposing it; pointer
  comparison is address-based.
- Stack objects are `MemoryObject`s with an Alive/Dead state;
  `lifetime.start/end` set that state and fill the bytes with `undef`/`poison`
  (`Interpreter.cpp`).

What it does not implement yet, and what the new model must therefore specify
first:

- `lifetime.start/end` do not touch provenance: there is no invalidation at
  the end of a live range and no fresh provenance at a new start. This is the
  subject of #230810 (a stack-reuse program that should be UB currently
  passes because "the provenance doesn't change between iterations"), and the
  proposed versioning is not landed.
- Addresses are never reused: every `MemoryObject` gets a monotonically
  increasing address (plus padding so that a wildcard provenance resolves to
  at most one object), so storage reuse / stack coloring cannot be judged by
  llubi yet.

The design work does not wait for these extensions: the model is delivered as
an operational semantics (step-by-step rules), and `llubi` is extended
afterwards to implement the same rules.

## 2.6 Summary of the gaps

| Property | LangRef | Verifier | InstSimplify/Combine | StackColoring | Alive2 | Miri |
| --- | --- | --- | --- | --- | --- | --- |
| Distinct live allocas have distinct addresses | not stated | n/a | assumed, not checked | violated (#132085) | yes | yes |
| Non-overlapping lifetimes may share storage | not stated | n/a | ignored (folds anyway) | yes (first-use shrink) | yes | yes |
| Address fixed across live periods | "second start does not change the address" | not checked | assumed | not modeled | fixed at definition | can change (fresh block per live period) |
| Pointers invalidated after `lifetime.end` | only memory accesses; `icmp`/`ptrtoint` "return a valid result" | not checked | assumes comparisons after end are meaningful | L7 "all pointers invalidated, unless degenerate" | block id freed; access UB | yes (StorageDead) |
| `icmp` compares address bits | yes (2025 wording) | n/a | yes, but folds based on identity | unrelated | yes with block-based nondeterminism | yes |
| Loads from dead stack objects | poison (2025) | n/a | `isSafeToSpeculate` ignores lifetime | reuse is compatible | UB | UB (dead storage) |
| Nested/repeated markers for one alloca | no nesting semantics (first `end` wins) | not checked | deletes empty pairs (#131927) | "degenerate" slots conservative | n/a | n/a |
| Stores to dead stack objects | UB | n/a | LICM store promotion may violate it (no live reproducer; spec gap) | n/a | UB | UB |
| Lifetime markers well-formed | not specified | not checked | deletes some, moves others | shrinks, ignores start | n/a | n/a |

The table is the concise statement of why the problem is considered
unresolved: no two columns agree completely, and the middle-end/backend
columns are the load-bearing ones for real code.
