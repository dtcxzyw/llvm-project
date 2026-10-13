# 06 — Optimizations and Frontends

## 6.1 `research/problem/05-optimizations-to-preserve.md` section by section

| `05` item | ESC effect |
| --- | --- |
| §5.1.1 block-scope reuse | Kept: disjoint declared ranges are merged by the layout. The 4 KiB compression of the example required merging two both-live objects; measured, today's compiler does not produce it either (8200 B in both configurations), and it is unsound under the source rules. |
| §5.1.2 inlining / loops | Kept: cloned objects and ranges; the layout merges across call sites. Ranges are materialized explicitly for clones (an exact IR value, not marker matching) and there are no degenerate slots. Loops are per-iteration ranges. |
| §5.1.3 Rust MIR | (1) reuse after last use: tight declared ranges; (2) merging live locals: forbidden by the language, not expressed; (3) copy elimination: MemCpyOpt via range extension or unobserved removal. |
| §5.1.4 C++ temporaries | Enabled: one object + one range per full-expression; the D74094 blocker disappears. |
| §5.1.5 marker-to-slot mapping | Deleted: no L1–L7, no first-use, no degenerate slots, no depth-limited matching. |
| §5.2.1 C++ self-assignment | Preserved by the mutating fold + constraint; no escape precondition. |
| §5.2.2 heap/stack disjointness | Preserved via the shared model (F5). |
| §5.2.3 unescaped/guess folds | Dropped (F9); the unsound half of `foldAllocaCmp`. |
| §5.2.4 `unnamed_addr` | Unchanged (globals). |
| §5.2.5 `byval` | Foreign storage (F5b): the source relation is enforced by M3 (different live activations) and, after inlining, by M1 (the byval storage is live across the inlined region); the constant fold is deferred to inlining. |
| §5.3.1 stores before `end` are dead | `frame.end` is an exact terminator. |
| §5.3.2 stores before start are dead / loads poison | `frame.range` resets contents; loads before it are poison. |
| §5.3.3 memory-use analysis | Range ops are byte-exact clobbers on the object; no marker may-alias games (`#194940`/`#132952` become structurally impossible). |
| §5.4 MemCpyOpt | Extension always sound; shrinking needs the no-access proof; no loop `end` insertion (`#66403` gone). |
| §5.5 speculation/pass interplay | Loads out of a range: poison (allowed); stores out: UB with an exact query; empty range deletion harmless; operand rewrites impossible (V3). |
| §5.6 coroutine frame selection | A range of the object spans the suspend (or its address lives across it); address stability automatic. |
| §5.7 alias analysis | Different objects: **NoAlias** — if they may be simultaneously live, M1 places them at disjoint extents; if they are not, an access through the dead one is poison/UB, so co-location is unobservable. Same object: MayAlias. This matches today's BasicAA for distinct allocas and does not regress it. |
| §5.8 sanitizers | Ranges are the poison/unpoison brackets; operands are direct, so no marker-visibility fallback is needed (the old `HasUntracedLifetimeIntrinsic` path no longer exists in this checkout). |
| §5.9 unsound transforms (1)–(8) | (1) folds carry constraints; (2) overlapping ranges never co-locate; (3) stores outside ranges are UB with an exact query; (4) range deletion cannot invalidate folds; (5) clobbers and poison preserved; (6) one placement, no zapping; (7) no observation-based semantics; (8) no marker synthesis. |

## 6.2 Behaviours that must be expressible as illegal

| Behaviour | Forbidden by |
| --- | --- |
| folding equality without a permanent justification | F3–F6 (fold ⇒ constraint) |
| co-locating objects whose ranges overlap | M1; V6 certificate |
| moving a store out of a live range | R-STORE UB |
| treating a dead load as a real load | R-LOAD poison |
| deciding identity from observation sites | no observedness in the semantics |
| remarking/shrinking the declared lifetime of an address-observed object | ranges are prescriptive; shrinking needs the no-access proof **and** the observation condition (2.6.3) |

## 6.3 Effect on specific passes and analyses

- **InstCombine / InstSimplify**: the pointer-`icmp` path implements F1–F13.
  Read-only simplifications use F1/F3/F4/F5; mutating folds add constraints for
  F2/F6. `foldAllocaCmp`'s guess half is deleted.
- **DSE / MemorySSA / MDA**: objects are extents; `frame.range` is a write
  (reset to `undef`) of the object's bytes, `frame.end` a terminator/clobber of
  it; alias queries are precise (§6.3.1). Without this definition the calls
  would be full clobbers and the promised optimizations would be lost.
- **mem2reg / SROA**: promotion deletes objects; independent splits only for
  unobserved objects; no sub-extents.
- **GVN / LICM / SimplifyCFG**: range ops are clobbers of the object; loads
  hoisted above an opener are poison; stores hoisted out of a range must be
  prevented (`#51838` becomes a checkable query); constraints are entry-scoped
  declarations and need no special handling beyond staying at the entry block
  when code is cloned.
- **MemCpyOpt**: extension or unobserved removal.
- **Inliner**: Section 2.6.6/`05` §5.4.
- **JumpThreading / loop transforms**: may clone ranges (new sites) and
  constraints (duplicates are idempotent); may extend ends; may not shrink
  without the conditions of 2.6.3.
- **CoroSplit**: the semantics is the unsplit activation; objects whose address
  lives across a suspend move to the coroutine frame and leave the stack model
  (heap-like, stable address, allocation-disjoint from the resumed frame and
  other frame allocations); range ops are rebuilt only where opener and
  accesses land in one split function, otherwise dropped — the relations stay
  guaranteed structurally (`02` §2.6.7, `05` §5.6).
- **ASan / HWASan / MSan**: range regions are the poison brackets; a pass that
  redirects an alloca's physical storage (`__asan_stack_malloc`) keeps the
  alloca as the model object (the fake stack is a placement detail) or
  declines (2.6.7); the `#157852` poison-vs-trap convention is unchanged.
- **SelectionDAG / GlobalISel**: objects become frame indices; ranges emit no
  code (except optional sanitizer poison); the layout pass replaces
  `StackColoring`.
- **`captures(address)`**: the precision knob for the inliner rule and the
  split/merge preconditions.

### 6.3.1 `frame.*` memory effects and the analysis ports

The three intrinsics are declared so that generic analysis is safe by
construction, and a bounded set of precision hooks raises them to object-extent
precision. The declarations (TableGen, `Intrinsics.td`):

```tablegen
def int_frame_range
  : DefaultAttrsIntrinsic<[LLVMMatchType<0>], [llvm_anyptr_ty],
                          [IntrArgMemOnly, IntrWriteMem]>;
def int_frame_end
  : DefaultAttrsIntrinsic<[], [llvm_anyptr_ty],
                          [IntrArgMemOnly, IntrWriteMem,
                           NoCapture<ArgIndex<0>>]>;
def int_frame_separate
  : DefaultAttrsIntrinsic<[], [llvm_anyptr_ty, llvm_anyptr_ty],
                          [IntrWriteMem, IntrInaccessibleMemOnly,
                           NoCapture<ArgIndex<0>>, NoCapture<ArgIndex<1>>]>;
```

- `frame.range`/`frame.end` print as `memory(argmem: write)`: not trivially
  dead, and generic `getModRefInfo(Call, Loc)` returns Mod exactly when the
  operand's object extent aliases `Loc`. They need no per-pass special case to
  be *sound*; they need one shared precision hook.
- `frame.range` deliberately has **no** `NoCapture`: the result is derived from
  the operand, which LLVM models as a capture. Instead `frame.range` is added
  to `isIntrinsicReturningPointerAliasingArgumentWithoutCapturing`
  (`ValueTracking.h:454`) with `return !MustPreserveProvenance;` — the same
  passthrough treatment as `launder.invariant.group` (`ValueTracking.cpp:7303`)
  — so `getUnderlyingObject` resolves a range value to its object and capture
  tracking sees a passthrough, not a capture.
- `frame.separate` must survive DCE but must disturb nothing:
  `IntrNoMem + IntrHasSideEffects` is turned into `MemoryEffects::unknown()`
  (`IntrinsicEmitter.cpp:497`) — a full clobber, unacceptable —
  `IntrWriteMem + IntrInaccessibleMemOnly` is the `llvm.assume` recipe
  (`memory(inaccessiblemem: write)`): AA answers `NoModRef` for any accessible
  location and DCE keeps the call. It still needs two explicit MemorySSA hooks
  (`MemorySSA.cpp:1776`, next to `assume`, creates no access; `:293`, next to
  the `assume` clobber check) so it is not modeled as a clobber. It is a
  *fact*, not an access; `MemoryEffects` cannot express it, so a small
  dedicated analysis (`FrameSeparateInfo`) exposes it to BasicAA and to the
  pointer-equality folds — the one place where consumers must be taught
  explicitly.

Semantically:

| intrinsic | bytes | analyzers must model it as |
| --- | --- | --- |
| `frame.range(o)` | reset to `undef` | a **def of the whole extent of `o`** (kill): a reached opener makes a preceding load `undef` (GVN/NewGVN) and preceding stores dead |
| `frame.end(r)` | unchanged | a **terminator/clobber of the whole extent of `o`**: earlier stores are dead, later accesses are poison/UB (DSE `getLocForTerminator`/`isMemTerminatorInst`) |
| `frame.separate(a,b)` | unchanged | nothing (an `assume`-style fact); never removable |

**The hook architecture** (from the full audit of `llvm.lifetime` consumers in
this checkout: **168 distinct sites in 68 files**; the complete per-consumer
table is `work/review/frame-memory-effects.md`):

- **One shared precision hook** — `MemoryLocation::getForArgument`
  (`MemoryLocation.cpp:220-234`): generalize the existing
  `dyn_cast<AllocaInst>` to `resolve` (`02` §2.2.4), returning
  `MemoryLocation(object, precise(size))` for `frame.range`'s object and
  `frame.end`'s range value. Most consumers (BasicAA's per-arg refinement,
  GVN's location queries, MemCpyOpt, LICM) inherit their precision from here;
  the few that build locations themselves are the two hooks below and the DSE
  terminator.
- **Two semantic hooks** — MDA's "reached an opener while scanning backwards ⇒
  `MemDepResult::getDef`" (`MemoryDependenceAnalysis.cpp:427-455`, which is
  what makes GVN/NewGVN fold the load to `undef`: `GVN.cpp:1727`,
  `GVN.cpp:2763`/`NewGVN.cpp:1500`) and DSE's terminator handling
  (`DeadStoreElimination.cpp:1491-1508`) plus the never-remove rule
  (`:1422`).
- **One new fact source** — `FrameSeparateInfo`, consulted by BasicAA next to
  the existing `separate_storage` assume path
  (`BasicAliasAnalysis.cpp:1636-1678`) and by the fold funnel (`04` §4.6).
- Everything else (Attribute/capture tracking, LCSSA, PredicateInfo,
  JumpThreading, LSR, PartialInlining, CodeExtractor, CoroFrame, SafeStack,
  StackProtector, ASan/HWASan/MSan/MTE, TypeSanitizer, MoveAutoInit, VPlan,
  LoopVectorize, LowerMatrixIntrinsics, InferAddressSpaces, TRE,
  CodeGenPrepare, SelectionDAG/FastISel/GlobalISel, …) is a mechanical
  operand-shape port from the lifetime case, listed with file:line in the
  report. Three rules that are *not* mechanical:
  - The three intrinsics must be **erased at instruction selection** (and by
    `IntrinsicLowering`): `frame.range`, `frame.end` and `frame.separate`
    produce no machine code at all (sanitizers optionally lower a range/end
    into poison/unpoison calls first). A backend that does not recognize them
    would otherwise emit a call to an undeclared function.
  - `frame.separate` is an **entry-block declaration** (V1). Passes that clone
    or splice code must keep it at the (single) entry block and deduplicate —
    in particular the inliner rehosts callee constraints at the caller's entry
    instead of splicing them with the body, and block-duplication (unrolling,
    JumpThreading) must not clone a constraint into a non-entry block.
  - `frame.range`/`frame.end` are **clobbering** users (the opposite of the
    `MoveAutoInit.cpp:85` lifetime treatment) and **not deletable**
    (`Local.cpp:470`; `InstCombineCalls.cpp:3858` may only delete a pair whose
    range value is unused **and** whose object is address-unobserved, because
    deleting a pair is a shrink, `02` §2.6.4).
  - A range value can **never be re-pointed** (V3): passes that replace an
    alloca or move markers (`PromoteMemoryToRegister.cpp:94`,
    `SROA.cpp:4141`, `SROA.cpp:1270`, `Coroutines/CoroFrame.cpp:1201`,
    `CodeExtractor.cpp:490`, `InferAddressSpaces.cpp:549`,
    `ControlHeightReduction.cpp:1585`, `HWAddressSanitizer.cpp:1354`) must
    either decline or create a fresh object with a fresh range; rewriting the
    range value's operand is a verifier error, and silently dropping an opener
    is a soundness bug.
  - Passes that predicate or phi-replace operands
    (`LCSSA.cpp:114`, `PredicateInfo.cpp:301`) must not touch range values;
    a range handle is a first-class value that may cross calls, but not be
    restructured.

**Where object-extent precision is not available from the current IR** (stated
rather than papered over):

- `llvm.structured.alloca` / `parallel_alloca`: `MemoryLocation.cpp:223`
  recognizes only `AllocaInst` and falls back to `getBeforeOrAfter`;
  `getBaseObjectSize` (`MemoryBuiltins.cpp:582`) has no case and the back end
  (`SelectionDAGBuilder.cpp:8121`, `IRTranslator.cpp:3062`,
  `AddressSanitizer.cpp:980`) requires an `AllocaInst` for a frame slot. With
  current IR the clobbers are sound but imprecise; closing this needs an
  explicit size/layout story (the `elementtype` on `StructuredAllocaInst`
  covers the common case; the back end needs the frame-slot representation).
- Objects erased by promotion/splitting: a range value cannot be re-pointed,
  so the only correct ports are "decline" or "new object + new range"; there is
  no in-place rewrite.
- DSE's ability to *remove stores of a previous range* requires normalizing
  the bases of stores that went through the previous range value to the common
  object (`isOverwrite`, `DeadStoreElimination.cpp:1195`); without that
  normalization the opener remains a barrier but does not kill the previous
  range's stores. This is a precision item with a sound fallback.

Nothing in this list needs alias analysis to find lifetimes: the object always
comes from `resolve` on the instruction's own operand, and every consumer
either inherits the hook or declines.

## 6.4 Frontends

**Migration cost, stated plainly.** Every access inside a declared range must go
through a range value. For a frontend this is an addressing-layer change
(clang's `Address`/`LocalDeclMap`, rustc's `PlaceRef`, the Swift/Julia/CIR
equivalents), not a local pointer swap. Three mitigations: an object with no
explicit range keeps the implicit whole-function range (semantically unchanged;
the upgrade synthesizes a use-region range for the unobserved ones, so
marker-free IR also keeps its frame size, `07` §7.2 step 8); a frontend can
migrate variable by variable; and the upgrade pass rewrites accesses with an
implicit-range fallback when provenance cannot be preserved. Freshness
(frontend need 4) exists for range-derived pointers.

**Range precision is the frontend's responsibility.** A declared range is the
semantic fact (C1): two objects whose declared ranges overlap must have
different addresses, and an address observation outside every range sees only
the placement. Therefore a frontend may end a range only at a point where
(i) no pointer of the object is observed (no `icmp`/`ptrtoint`/`ptrtoaddr`/
capture/`frame.separate`) until the next opener, and (ii) the source language
imposes no distinct-address guarantee for the object at that point. The safe
default for an object whose address is ever compared is the full lexical scope
(declaration to scope exit, all exit paths); a frontend that wants tighter
ranges (last use, Julia-style use regions, C++ full-expressions) must show
(i)+(ii) just as a compiler pass would (2.6.3). This is the mirror image of the
compiler rule that ranges of an address-observed object are not shrunk.

The language contracts this matches: C/C++ require distinct addresses only for
objects whose *lifetimes* overlap (C11 6.5.9p6 and the lifetime rules; pointers
of dead objects become indeterminate), and Rust documents that pointers to
different allocations may compare equal once one is dead. ESC's
placement-with-one-choice-per-activation gives exactly these contracts plus
consistency for every observation channel.

### C / C++ (clang, CIR)

- Address-taking locals: object + one range per scope (declaration to scope
  exit, on all exit paths); `goto`-bypassed declarations: implicit whole-object
  range (the `PR28267` suppression becomes "no range").
- Temporaries: one range per full-expression. A temporary whose materialization
  is conditional, or whose cleanup block is not dominated by the opener (V3
  forbids a PHI handle), falls back to hoisting the opener to the entry block
  (loss of reuse) or to the implicit range. C23 temporary-lifetime objects
  ("need not have a unique address") are conservatively treated as distinct
  while live; they share when their declared ranges are disjoint.
- EH: `end`s in cleanup/landing-pad paths.
- `sret`/NRVO/`byval`: caller objects; callee sees foreign pointers.
- Optional `distinct` for ABI/language guarantees (e.g. GC roots; `swifterror`
  allocas stay out of the model, ABI-special as today).
- ASan: ranges are the unpoison/poison points.

### Rust

- `StorageLive`/`StorageDead` → `frame.range`/`frame.end`. A refresh is a new
  range on the same object (stable address) or a new object (address may
  change), rustc's choice.
- Dangling-pointer comparisons are consistent (one placement); `HashMap<*T>`
  works for live locals (overlapping ranges are separated).
- `ptr::eq`/address hashing read the placement.

### Julia

- GC-frame liveness: opener at first use, end at last use (the 46–67 % frame win
  becomes expressible without a backend shrink); `distinct` where roots must not
  be merged.

### Swift/ObjC

- ARC cleanups are cleanup paths with `frame.end`s; temporaries get ranges.

### `structured.alloca`, `parallel_alloca`, MLIR `alloca_scope`

- `structured.alloca`: an object with an opaque physical size; ranges and
  constraints work at the base; interior access stays `structured.gep`. The
  byte extent is not derivable from the current IR (`06` §6.3.1), so clobbers
  are sound but imprecise until an explicit size/layout story (or the V6 layout
  analysis plus a frame-slot representation) exists.
- `parallel_alloca`: lanes are objects (a lane whose address must be unique is
  `distinct`); the anchor value is a range over the lane's object.
- MLIR `alloca_scope`: an object per site + ranges at scope entries/exits.

### What frontends must emit

| Annotation | Meaning | Default |
| --- | --- | --- |
| `frame.range`/`end` | declared live scopes; the access handles | implicit whole-function range |
| `distinct` | never co-locate this object with anything | omitted |
| `frame.separate(a,b)` | a guarantee the compiler cannot infer | not emitted; folds provide the ones they need |
| `captures(address)` | whether a call may observe a pointer's address | unknown = captures (conservative) |

Frontends do **not** manage reuse, commitments or proofs: they declare scopes,
and the compiler does the rest.

## 6.5 Pass sweep (categories)

Everything in the tree that today inspects or rewrites `llvm.lifetime`,
`AllocaInst` identity, or frame layout must be ported. The lifetime surface in
this checkout is **168 sites in 68 files** (counted file:line in
`work/review/frame-memory-effects.md`; the precise attribute set and the
consumer list are `06` §6.3.1). This proposal fixes the *rules* those sites
must follow, not the port itself:

- **range construction/upgrade**: `frame-upgrade`, AutoUpgrade, clang/Rust
  emission;
- **range motion and deletion**: inliner, loop transforms (unroll, version,
  idiom), JumpThreading/SimplifyCFG, CodeExtractor/HotColdSplit/PartialInline;
- **memory-effect users**: DSE, MemorySSA/MDA, GVN, LICM, MemCpyOpt, SROA,
  PromoteMemToReg, DSE-of-lifetime patterns;
- **frame selection**: `StackLifetime`, CoroSplit/CoroFrame, SafeStack,
  ASan/HWASan frame replacement, `-fstack-size-section`;
- **layout**: the new packing pass in place of `StackColoring`;
- **verifier and the instrumented checkers** (`03`).

The audit also flagged that several of these passes (`HotColdSplit`,
`LoopVectorize`, `LowerMatrixIntrinsics`, `GlobalOpt`, TRE) create or move
accesses and must be taught the range-value rule; the fallback (keep the
implicit range/object value) is always available when a pass cannot thread a
range value.
