# 06 — Impact on Optimizations and Frontends

## 6.1 `05-optimizations-to-preserve.md` section by section

| `05` item | AGS effect |
| --- | --- |
| §5.1.1 block-scope reuse | Kept: block scopes are ranges; disjoint scopes `MayCollide` false and share a group. The pass's own 4 KiB result required merging two *both-live* objects; measured, today's compiler does not produce it either (8200 bytes in both configurations, `05` §5.8), and it is unsound under C semantics. |
| §5.1.2 inlining / loops | Kept and simplified: cloned objects, copied ranges, injective group mapping, ends on exits. No marker synthesis, no degenerate slots. The loop case is a range per iteration. |
| §5.1.3 Rust MIR merging | (1) reuse after last use: expressible (tight ranges); (2) merging two live locals: forbidden, as Rust requires (UCG#206); (3) copy elimination: MemCpyOpt via extension or unobserved-object removal. |
| §5.1.4 C++ temporaries | Enabled: a temporary is an object + one range at the full expression; the D74094 blocker (unreliable markers) disappears. |
| §5.1.5 marker-to-slot mapping | Deleted: no L1–L7, no first-use, no degenerate slots, no `GetUnderlyingObjects` depth limit. |
| §5.2.1 C++ self-assignment via `sret` | Preserved by construction (the pair `MayCollide`; the commit separates; the fold follows). No escape precondition (unlike `foldAllocaCmp`). |
| §5.2.2 heap/stack disjointness | Preserved via the shared model's allocation disjointness (F4); AGS contributes the frame side. |
| §5.2.3 unescaped/guess folds | Dropped (F9); the unsound half of `foldAllocaCmp`. |
| §5.2.4 `unnamed_addr` merging | Unchanged (globals, not stack); the one-way rule is the template for groups. |
| §5.2.5 `byval` | Kept as a shared-model storage class (F4); after inlining, a `byval` copy is a caller object and participates normally. |
| §5.3.1 stores before `lifetime.end` are dead | `frame.end` is an exact terminator for the object's/sub-extent's bytes (operand-defined). |
| §5.3.2 stores before start are dead; loads poison | `frame.range` resets contents structurally; loads before the opener are poison (R-LOAD). `PromoteMemToReg`'s `store undef` patch is unnecessary. |
| §5.3.3 memory-use analysis | `frame.range`/`frame.end` are byte-exact clobbers on `[Π(o)+off, +size)`; no may-alias matching. `#194940`/`#132952` become structurally impossible. |
| §5.4 MemCpyOpt extension | Extension is always sound; shrink only with the 2.6.3 proof. No `end` insertion in loops (`#66403` gone). |
| §5.5 speculation/pass interplay | Loads out of a range: poison (allowed). Stores out: UB, and the pass has an exact query. Empty-pair deletion harmless. Marker operand rewrites impossible by V3. |
| §5.6 coroutine frame selection | Exact: range spans a suspend. Address stability automatic. |
| §5.7 alias analysis | Stronger: different non-⊥ groups ⇒ NoAlias (M2); different objects uncommitted ⇒ MayAlias (may co-locate); same object ⇒ MayAlias with the exact sub-extent structure. AA and address identity now read the same relation instead of contradicting each other (UCG#390). |
| §5.8 sanitizers | One-to-one regions: `frame.range` = unpoison + undef, `frame.end` = poison. No `HasUntracedLifetimeIntrinsic` give-up (operands are direct). The `#157852` poison/UB asymmetry is kept. |
| §5.9 unsound transforms (1)–(8) | (1) folds are committed-only; (2) overlapping ranges never co-located; (3) stores outside ranges are UB with an exact query; (4) range deletion cannot affect address facts; (5) clobbers are exact and poison is preserved; (6) dead pointers are never zapped and all observations read one placement; (7) no observation-based rule exists; (8) no marker synthesis. |

## 6.2 The optimizations that must be expressible as *illegal*

| Behavior (`05` §5.9) | What forbids it in AGS |
| --- | --- |
| folding equality of two objects with no committed separation | F5/F6: folds read only `distinct`/different groups |
| co-locating may-colliding ranges | M1; V6 certificate |
| moving a store out of a live range | R-STORE UB; the range query is operand-defined |
| deleting range structure that carried a separation | separations live in groups, not in ranges |
| treating a dead load as a real load | R-LOAD: stale provenance is poison |
| deriving identity from observation sites | there is no "observed" rule in the semantics |
| synthesizing markers whose meaning a pass deletes | groups are operands; folds do not write |

## 6.3 Effect on specific passes and analyses

- **InstSimplify / InstCombine**: the pointer-`icmp` path is rewritten to the
  fold matrix (Section 4.2). `foldAllocaCmp`'s guess half is deleted; the
  capture-tracker machinery is no longer needed for alloca pairs. No pass adds
  facts.
- **DSE / MemorySSA / MDA**: objects and sub-ranges are byte extents;
  `frame.range` is a reset, `frame.end` a terminator. A store or load whose
  pointer is admitted by a live range is an access to that extent, so alias
  queries are precise; speculation rules are the existing poison/UB ones.
- **mem2reg / PromoteMemToReg / SROA**: promotion deletes objects (fine when
  the address is not observed). Splits use sub-extents by default; independent
  splitting requires the unobserved condition (2.6.4).
- **GVN / LICM / SimplifyCFG**: `frame.range`/`frame.end` are clobbers of the
  extent; loads hoisted above an opener are poison; stores hoisted out of a
  range are UB and must be prevented (the `#51838` gap becomes a checkable
  query). Range values are ordinary SSA values for GVN; the object value is
  address-only.
- **MemCpyOpt**: copy elimination by range extension (sound) or by removing
  unobserved objects.
- **Inliner**: Section 2.6.7 and `05` §5.5.
- **JumpThreading / SimplifyCFG / Loop transforms**: may duplicate ranges
  (clones are new sites), may move `end`s later (extension), may not move them
  earlier without the shrink proof.
- **CoroSplit**: frame selection by the suspend query; `Π` preserved.
- **ASan / HWASan / MSan**: range regions are the poison brackets; the
  replacement of an alloca by `__asan_stack_malloc` must keep the object and
  ranges (the call result is the object's storage); the `#157852` trap
  convention is unchanged.
- **SelectionDAG / GlobalISel**: objects become frame indices; ranges emit no
  code (except optional sanitizer poison markers); the layout pass replaces
  `StackColoring`.
- **AA / BasicAA**: as in §6.1's §5.7 row.
- **`captures(address)`**: becomes the precision knob for the pass obligations
  (inlining, splits, shrinking); the semantics does not depend on it.

## 6.4 Frontends

### C / C++ (clang, CIR)

- Each address-taking local: an object; scope entry/exit: `frame.range` /
  `frame.end`; `goto`-bypassed declarations: implicit whole-function range (the
  existing `PR28267` suppression becomes "no opener"); EH destructors: `end`s on
  cleanup paths (the same place clang emits `lifetime.end` today).
- Temporaries: a range per full-expression (unblocks D74094 / `#43598`).
- C23 temporary-lifetime objects: they may share a group; no `distinct`.
- `sret`/`NRVO`/`byval`: the caller's object with a range covering the call;
  inside the callee an argument is a foreign pointer.
- ASan: `frame.range`/`frame.end` are the unpoison/poison points.

### Rust

- `StorageLive`/`StorageDead` → `frame.range`/`frame.end`; refresh → end+range
  (same object, stable address) or a new object in the same group (address may
  change).
- Dangling-pointer comparisons are consistent (one placement); `HashMap<*T>`
  works because live locals are separated (they `MayCollide`).
- `ptr::eq`/address hashing read the placement.

### Julia

- GC-frame liveness: opener at first use, ends at last use (the frontend
  declares what it means); `distinct`/fresh groups for roots that must not be
  merged. The frame reductions of JuliaLang/julia#62369 become expressible
  without the unsound shrink (the frontend knows the liveness).

### Swift/ObjC

- ARC cleanups are EH cleanup paths with `frame.end`s; temporaries get ranges.

### `structured.alloca`, `parallel_alloca`, MLIR `alloca_scope`

- `structured.alloca`: an object with an opaque physical size; groups and
  ranges work at the base; interior access stays `structured.gep` (target
  layout); markers convert to ranges in the upgrade.
- `parallel_alloca`: one anchor per activation is a range value over an implicit
  object of the allocation site; groups apply to the objects; the vectorizer
  must express per-lane identity as separate objects or groups (an open detail,
  `08`).
- MLIR `alloca_scope`: lowers to an object per site plus ranges at scope
  entries/exits.

### Annotations frontends produce

| Annotation | Meaning | Default |
| --- | --- | --- |
| `group %g` | this object may share with `g`'s members, separated from other groups | omitted (uncommitted; `frame-commit` assigns) |
| `distinct` | never share with anything | omitted |
| `captures(address)` on calls | the callee may observe/compare the pointer's address | unknown = captures (conservative) |
| precise ranges | where the object is accessible | whole-function range |

## 6.5 Frontend patterns that must remain expressible

| Pattern | AGS encoding |
| --- | --- |
| C block scopes | ranges per scope; siblings share |
| C++ temporaries | ranges per full-expression |
| `goto`/computed goto into scopes | implicit whole-function range (or opener at block entry) |
| C++ EH cleanup | ends in landing pads; missing ends widen |
| coroutine locals | ranges across suspends; frame selection by the suspend query |
| Julia GC roots | ranges from the frontend's liveness; `distinct` where needed |
| `byval`/`sret` | caller objects; callee sees foreign pointers |
| `setjmp` | R-LONGJMP conservative rule |
| GC roots in registers | promotion deletes objects; the range structure tells which objects are address-taken |
