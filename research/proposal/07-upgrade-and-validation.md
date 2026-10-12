# 07 — Upgrade Path and Validation Plan

## 7.1 Input formats

AGS supports three input formats:

1. **New IR**: objects with optional groups/`distinct`, `frame.range`/`frame.end`,
   no `llvm.lifetime`. Verified by V1–V5 (`03`), folded by the matrix (`04`).
2. **Legacy IR**: `alloca` + `llvm.lifetime.start/end` (the current one-argument
   form). This is *today's semantics*: the module is marked legacy at parse/load
   time; the intrinsics are accepted and the old backend behavior is available
   for a transition window. A mandatory early pass `frame-upgrade` converts it
   (below).
3. **Pre-2025 bitcode** (two-argument `lifetime`): `AutoUpgrade` already drops
   the size operand (`#150248`); the result is format 2.

Plain `alloca` with no markers and no upgrade is also valid **new** IR: it is an
uncommitted object with an implicit whole-function range. Its semantics is
exactly today's marker-free `alloca` (live from entry, never merged, no
alloca-alloca folds) except that the placement is a single consistent choice.

## 7.2 `frame-upgrade`

Runs at the head of the pipeline for legacy modules (and is available for
textual IR as a normal pass). It is a rewriting pass; after it runs, the module
is non-legacy and V1–V5 apply.

1. **Marker-free `alloca`**: keep the object; do *not* create explicit ranges.
   The object has an implicit whole-function range; all its uses keep working.
   This is a zero-cost, behavior-preserving conversion (it is already new IR).
2. **Single marker pair** (`alloca; start; …uses…; end`):
   - create `%r = frame.range(%o)` at the `start` (or hoisted to the nearest
     common dominator of the uses, if the `start` is conditional — a widening);
   - rewrite every *access* use of `%o` inside the region to `%r`;
   - rewrite the `end` to `frame.end(%r)`;
   - address-only uses may keep `%o` (same address).
3. **Several pairs / inlined output** (one `start`, one `end` per exit path, or
   a range per loop iteration):
   - partition the uses by the live region that dominates them; create one
     range per maximal live period; rewrite accesses accordingly; each `end`
     becomes an `end` of its period; a period whose uses cannot be assigned
     (a pointer that crosses a period boundary, the `#95630` shape) is
     collapsed into the containing/whole-function range;
   - a `start` executed while a previous period is still live (today's
     "refresh" reading) becomes `frame.end` + `frame.range`;
   - a path that reaches an `end` without its `start` becomes a no-op `end`
     (the range is simply not live there) — matching today's semantics and
     avoiding any verifier failure.
4. **Failures** (computed goto shapes, casts that hide the marker, irreducible
   CFG): fall back to a whole-function range (sound; no reuse for that object),
   which is exactly today's marker-free behavior.
5. Drop the `llvm.lifetime` calls; `poison` operands disappear with them.
6. Mark `frame-commit` to run next (objects are left uncommitted; the commit
   assigns groups).

The conversion never makes a defined access undefined: it only ever *widens*
ranges relative to the old semantics (the fallback is the widest). The current
`#153917`/`#185646` bitcode-churn experience is avoided by using new intrinsic
names (`llvm.frame.*`): an old compiler reading a new module fails cleanly
("unknown intrinsic") instead of misinterpreting a changed signature.

## 7.3 Deprecation

- `llvm.lifetime.start/end` keep parsing; a deprecation note replaces the
  semantic text; the verifier warns (not errors) on residual markers in
  non-legacy modules.
- `FrameUpgrade` is required before `-verify-each` can enforce V1–V5; this keeps
  every existing tool working while the new rules apply to upgraded IR only.
- `AutoUpgrade` runs the same conversion for old bitcode; it is total (every
  input maps to some AGS program).
- Out-of-tree producers that emit `alloca` (+ markers) keep working: they get
  the legacy behavior during the transition and a quality improvement after the
  upgrade; producers that never emit markers keep working unchanged.

## 7.4 Transition and compatibility notes

- **ABI**: none. Frame layout is not ABI; `byval`/`sret`/`swifterror` keep their
  calling conventions; the frame *size* may change (that is the point).
- **Tests**: lit tests that pattern-match `alloca` + markers keep working under
  the legacy flag; new tests use `frame.*`; both passes are individually
  available (`-passes=frame-upgrade,frame-commit,frame-layout`) for testing.
- **`llvm.structured.alloca`**: object with opaque physical size; markers on it
  convert to ranges; its layout engine must respect group separation (its
  opaque layout already controls physical placement).
- **MLIR**: `alloca_scope` lowers to objects + ranges; no new MLIR constructs
  required.
- **`-fno-stack-reuse`-style knobs**: expressed as `distinct`/fresh groups or as
  disabling the commit's merging; the semantics never depends on them (they are
  size knobs).

## 7.5 `llubi` extension plan (R10)

`llubi` is the implementation target; the machine of `02` is written to be
executable. Concretely:

1. **Objects and placement.** Extend `MemoryObject` with an `ObjectKind`
   (`StackObject`, `StackRange`, `Heap`, `Global`, `DynamicAlloca`); add a
   per-activation frame with a placement `Π` chosen at entry. Two placement
   modes:
   - *canonical*: place objects of one group at one base, different groups
     disjoint, packing by first-fit — the reference implementation's layout;
   - *enumerating*: for small programs, enumerate all placements that satisfy
     M1/M2/alignment (the co-location pattern per group is a finite choice);
     run the program under each and check that every folded comparison is
     consistent and that the behaviour set is not enlarged by a transformation.
     This is the model's conformance suite.
2. **Ranges.** `frame.range` creates a fresh `MemoryObject` *view* over the
   object's bytes with a fresh provenance tag and a live/dead state;
   `frame.end` kills it. Re-entry while live reports UB. `λ` is a map from range
   site to current instance.
3. **Access rules.** Implement R-LOAD/R-STORE: provenance resolution (range
   instance, implicit range, wildcard against the exposure map), admitted/poison/
   UB as in `02` §2.4. The existing `MemoryObjectState` machinery is the
   starting point; the new part is the *per-range* provenance and the
   "stale instance at a reused address is poison/UB" rule (this is exactly the
   `#230810` gap).
4. **Exposures.** `ptrtoint` records the admitting tokens live at the exposure
   (`ξ`); `inttoptr` creates a wildcard snapshot; accesses resolve against `ξ`.
   This gives the specified answer to `#230810` ("an exposed address cannot
   access a later range").
5. **Groups and folds.** `frame.group` tokens; the fold rules are implemented in
   `llubi` as assertions (a folded constant observed as a real comparison must
   agree with `Π`); `frame-commit` is run by the harness (or the interpreter can
   accept pre-committed IR).
6. **Cross-activation.** The call stack carries activations; pointers keep their
   `inv`; accesses resolve against the owning activation's `λ`; unwinding pops
   frames; `setjmp` is conservative; coroutine suspend/resume preserves the
   activation state.

Test suites for `llubi`:

- every reproduction of `03` (A1–A7, B1–B5, C1–C6, D1–D4) under canonical and
  enumerating placements: **no two observations of one execution may disagree**;
- the `#169361` program (fold + `assume` + dead overlap);
- the `#230810` program (exposed stack provenance across a refresh): the second
  access must be poison/UB;
- store-outside-range and stale-load programs (UB/poison);
- coroutine suspend, EH unwind, `longjmp`, thread-local frames;
- the "fold then shrink/split" harness: a mutant pass that violates 2.6.3/2.6.4
  must be detected by the debug checkers.

## 7.6 Tests for the compiler (when implemented)

- `llvm/test/Verifier/frame-*.ll`: one positive and one negative test per rule
  V1–V5.
- `llvm/test/Transforms/FrameUpgrade/*`: single pair, multi-pair (inliner
  output), nested starts, unbalanced ends, `#28641` `goto`, `#95630`
  captured-then-compared, opaque calls, computed goto fallback.
- `llvm/test/Transforms/FrameCommit/*`: fold-relevant conflict separation,
  re-run idempotence, monotonicity (no merge on re-run), frontend overrides,
  and the "conflict with no comparison stays uncommitted / reclaimable" case.
- `llvm/test/Transforms/FrameLayout/*`: packing, alignment, partial overlap,
  determinism, inlining, unrolling, SROA, coroutine splitting.
- `llvm/test/Transforms/InstCombine/frame-icmp.ll`: one test per fold-matrix
  row, including the "fold says false and the out-of-line function agrees"
  shape and the "uncommitted ⇒ no fold" shape.
- `llvm/test/CodeGen/X86/frame-realize.ll`: `StackColoring` no longer runs;
  cell packing; alignment; stack-size section.
- Corpus check: `opt -passes=frame-upgrade,frame-commit,frame-layout,verify`
  over the test-suite `.ll` files; assert 100 % verifier acceptance and no
  `-verify-frame-*` report.

## 7.7 Measurements that decide acceptance

| Claim | Measurement |
| --- | --- |
| the measured fold survives | inlined self-assignment shapes; llvm-test-suite `7zip/CPP/Common/MyString.h`; compare branch counts and code size against today |
| no stack regression | frame sizes over llvm-test-suite at `-O2`/`-Os` (today vs AGS with the commit's default policy), with the `foo` example as a known-equal anchor, and the `#143800` prototype's bar (0 % exec, 0 % compile, −0.1 % code, −1.4 % stack) as the reference |
| no compile-time regression | `-ftime-report` for `frame-upgrade`/`frame-commit`/`frame-layout`; verifier delta under `-verify-each` |
| reuse quality | size of the committed partition (groups per function), number of separate extents, total frame bytes; count of fold-relevant separations and of uncommitted conflicting pairs |
| fold materialization quality | how many materialized fold-relevant pairs actually folded; the residual waste metric (materialized pairs with no fold) and its frame-size cost |
| correctness | `llubi` enumerating mode over the catalogue; `alive2`-style checks where the model is expressible (not an authority) |
| sanitizers | `-fsanitize=address,hwaddress,memory` test runs; `-fsanitize-address-use-after-scope` |
| coroutines | frame-size tests (`#43598`, `#88806` cases) |
| `#132085`/`#45725` fixed | the dossier's reproductions, plus the C/Rust programs of `03` |

Acceptance criteria, in order:

1. every `03` class produces a *consistent* observation set under every valid
   placement (llubi enumerating mode);
2. the fold tests and the catalogue tests pass;
3. the stack/code-size measurements are within the agreed bar, with the
   deliberate `#34450` loss quantified;
4. the verifier and the new passes pass the corpus with no debug-checker
   reports.

## 7.8 What "done" means for the model itself

The model is delivered by this document set: entities and IR (`01`), step rules
(`02`), verifier (`03`), fold algebra and stability (`04`), reuse/layout (`05`),
impact and frontends (`06`), upgrade and validation (`07`), risks and open
problems (`08`). The implementation target is `llubi` (7.5); the compiler
implementation (passes, verifier, backend) is downstream work whose interfaces
are fixed here.
