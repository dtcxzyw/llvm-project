# 06 — Optimizations and Frontends

## 6.1 `05-optimizations-to-preserve.md` section by section

| `05` item | ESC effect |
| --- | --- |
| §5.1.1 block-scope reuse | Kept: disjoint declared ranges are merged by the layout. The 4 KiB compression of the example required merging two both-live objects; measured, today's compiler does not produce it either (8200 B in both configurations), and it is unsound under the source rules. |
| §5.1.2 inlining / loops | Kept: cloned objects and ranges; the layout merges across call sites; no marker synthesis, no degenerate slots. Loops are per-iteration ranges. |
| §5.1.3 Rust MIR | (1) reuse after last use: tight declared ranges; (2) merging live locals: forbidden by the language, not expressed; (3) copy elimination: MemCpyOpt via range extension or unobserved removal. |
| §5.1.4 C++ temporaries | Enabled: one object + one range per full-expression; the D74094 blocker disappears. |
| §5.1.5 marker-to-slot mapping | Deleted: no L1–L7, no first-use, no degenerate slots, no depth-limited matching. |
| §5.2.1 C++ self-assignment | Preserved by the mutating fold + constraint; no escape precondition. |
| §5.2.2 heap/stack disjointness | Preserved via the shared model (F5). |
| §5.2.3 unescaped/guess folds | Dropped (F9); the unsound half of `foldAllocaCmp`. |
| §5.2.4 `unnamed_addr` | Unchanged (globals). |
| §5.2.5 `byval` | Shared-model storage class (F5); after inlining it is a caller object. |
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

- **InstCombine / InstSimplify**: the pointer-`icmp` path implements F1–F10.
  Read-only simplifications use F1/F3/F4/F5; mutating folds add constraints for
  F2/F6. `foldAllocaCmp`'s guess half is deleted.
- **DSE / MemorySSA / MDA**: objects are extents; `frame.range` is a write
  (reset to `undef`) of the object's bytes, `frame.end` a terminator/clobber of
  it; alias queries are precise; speculation follows the existing poison/UB
  rules. Without this MemorySSA definition the calls would be full clobbers and
  the promised optimizations would be lost.
- **mem2reg / SROA**: promotion deletes objects; independent splits only for
  unobserved objects; no sub-extents.
- **GVN / LICM / SimplifyCFG**: range ops are clobbers of the object; loads
  hoisted above an opener are poison; stores hoisted out of a range must be
  prevented (`#51838` becomes a checkable query); constraints are
  position-irrelevant and need no special handling.
- **MemCpyOpt**: extension or unobserved removal.
- **Inliner**: Section 2.6.6/`05` §5.4.
- **JumpThreading / loop transforms**: may clone ranges (new sites) and
  constraints (duplicates are idempotent); may extend ends; may not shrink
  without the conditions of 2.6.3.
- **CoroSplit**: the semantics is the unsplit activation; objects whose address
  lives across a suspend move to the coroutine frame with their ranges and
  constraints; address stability follows from `Π`.
- **ASan / HWASan / MSan**: range regions are the poison brackets; a pass that
  replaces an alloca with a call (`__asan_stack_malloc`) rebases the object
  (ranges/constraints keep their operands) or declines (2.6.7); the `#157852`
  poison-vs-trap convention is unchanged.
- **SelectionDAG / GlobalISel**: objects become frame indices; ranges emit no
  code (except optional sanitizer poison); the layout pass replaces
  `StackColoring`.
- **`captures(address)`**: the precision knob for the inliner rule and the
  split/merge preconditions.

## 6.4 Frontends

**Migration cost, stated plainly.** Every access inside a declared range must go
through a range value. For a frontend this is an addressing-layer change
(clang's `Address`/`LocalDeclMap`, rustc's `PlaceRef`, the Swift/Julia/CIR
equivalents), not a local pointer swap. Three mitigations: an object with no
explicit range keeps the implicit whole-function range and needs **no** change
(so `-O0` and marker-free IR work unchanged); a frontend can migrate variable by
variable; and the upgrade pass rewrites accesses with an implicit-range fallback
when provenance cannot be preserved. Freshness (frontend need 4) exists for
range-derived pointers.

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

- `structured.alloca`: an object with opaque physical size; ranges and
  constraints work at the base; interior access stays `structured.gep`.
- `parallel_alloca`: one anchor per activation is a range value over an implicit
  object; per-lane identity as separate objects or `distinct` (open detail,
  `08`).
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
this checkout is 62 files / 152 sites (an independent audit's count); this
proposal fixes the *rules* those sites must follow, not the port itself:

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
