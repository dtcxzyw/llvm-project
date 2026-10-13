# 07 — Upgrade Path and Validation Plan

## 7.1 Input formats

1. **New IR**: objects with optional `distinct`, `frame.range`/`frame.end`,
   optional `frame.separate`, no `llvm.lifetime`.
2. **Legacy IR**: `alloca` + `llvm.lifetime.start/end` (current one-argument
   form): today's semantics; the module is marked legacy and `frame-upgrade`
   converts it at the head of the pipeline.
3. **Pre-2025 bitcode** (two-argument `lifetime`): `AutoUpgrade` already drops
   the size operand; the result is format 2.

Plain `alloca` with no markers is already valid new IR: an object with the
implicit whole-function range (never merged, no folds, exactly today's
marker-free behavior).

## 7.2 `frame-upgrade`

1. **Marker-free alloca**: keep the object; all uses work through the implicit
   range. No rewriting.
2. **Single pair** (`alloca; start; …; end`): create `%r = frame.range(%o)` at
   the `start` (hoisted to the nearest common dominator of the region's uses if
   the `start` is conditional — a widening); rewrite every **access** use
   reachable inside the region to `%r`. A GEP-chain computed before the `start`
   and used for an access inside the region is cloned on `%r` at the use site
   (provenance-safe); if the chain is shared across periods and cannot be cloned
   soundly, the object falls back to step 4. Address-only uses may keep `%o`
   (same address).
3. **Several pairs / inliner output**: one range per maximal live period. A use
   must be dominated by exactly one period on every path; if it can be reached
   from several periods, the object collapses to a single range covering all
   its periods (a widening, step 4). A pointer crossing a period boundary (the
   `#95630` shape) forces the collapse. A `start` executed on a live object
   becomes `end` + new `range`; an `end` without a `start` becomes a no-op end.
4. **Fallback** (computed goto shapes, hidden casts, irreducible CFG, chains
   shared across periods): keep the object and drop its explicit ranges; all its
   accesses use the implicit whole-function range. This is the universal
   widening; the object gets no reuse and no folds but stays fully defined.
5. **Old optimized bitcode**: a comparison may already have been folded by a
   previous compiler under the old "distinct allocas" assumption, and the
   current IR no longer shows the observation. To reproduce the old assumption,
   the upgrader marks every alloca whose address is observed (an `icmp`/
   `ptrtoint`/`ptrtoaddr` of a derived pointer, an escaping store of the
   pointer, or an address-capturing call) as `distinct`. This preserves the old
   behavior exactly where it mattered; the cost is lost reuse for observed
   objects in old modules, never correctness; the validation corpus quantifies it.
6. **Zero-size allocas** keep no ranges and no `distinct` ("may not be unique").
7. Drop the `llvm.lifetime` calls; `poison` operands disappear. Textual/textual
   IR goes through the `frame-upgrade` pipeline pass; bitcode goes through the
   reader hook (`AutoUpgrade`), which runs the same conversion.

The conversion only ever *widens* (the fallback is the widest); no defined
access becomes undefined. New intrinsic names (`llvm.frame.*`) avoid the
`#153917`/`#185646` bitcode-signature churn.

## 7.3 Deprecation

- `llvm.lifetime.start/end` keep parsing; a deprecation note replaces their
  semantics; the verifier warns on residual markers in non-legacy modules.
- `AutoUpgrade` runs the same conversion for old bitcode; it is total.
- Out-of-tree producers emitting `alloca` (+ markers) keep working; producers
  emitting no markers keep working unchanged (implicit ranges).

## 7.4 Compatibility notes

- **ABI**: none; frame layout is not ABI. `byval`/`sret`/`swifterror` unchanged.
- **Tests**: marker-based lit tests keep working under the legacy flag; new
  tests use `frame.*`; `frame-upgrade` is available as a pass.
- **`structured.alloca`**: object with opaque physical size; markers convert to
  ranges; its layout engine must respect constraints at the base.
- **MLIR `alloca_scope`**: lowers to objects + ranges.

## 7.5 `llubi` extension plan (R10)

The machine of `02` is the deliverable and `llubi` is the implementation target:

1. **Objects and placement**: `MemoryObject` gains kinds (`StackObject`,
   `StackRange`, `Heap`, `Global`, `DynamicAlloca`); frames carry `Π` chosen at
   entry. Two modes:
   - *canonical*: the layout's first-fit result;
   - *enumerating*: for small programs, enumerate all placements satisfying
     M1/M2 (co-location choices among objects with no constraint are finite),
     run under each, and check that every folded constant holds and that
     transformations do not enlarge the behaviour set. This is the conformance
     suite for the fold/constraint discipline.
2. **Ranges**: `frame.range` creates a fresh object view with a fresh
   provenance tag and live/dead state; `frame.end` kills it; re-entry is UB.
3. **Access rules**: provenance resolution (range instance, implicit range,
   wildcard against the exposure snapshot); admitted/poison/UB exactly as in
   `02` §2.4 — including the "stale instance at a reused address is poison/UB"
   rule (the `#230810` gap).
4. **Constraints**: `frame.separate` constrains the placement; the enumerating
   mode verifies that every folded comparison agrees with every admissible
   placement.
5. **Exposures**: `ptrtoint` records the tokens live at exposure; `inttoptr`
   snapshot resolution gives the specified answer to `#230810`.
6. **Cross-activation**: pointers keep `inv`; accesses resolve against the
   owning activation; unwinding pops frames; `setjmp` conservative; coroutine
   suspend preserves the activation.

llubi test programs: every reproduction of `03` (A1–A7, B1–B5, C1–C6, D1–D4)
under canonical and enumerating placements — no two observations may disagree;
`#169361` (fold + assume + dead overlap); `#230810` (exposed provenance across
a refresh); stale loads/stores; coroutine suspend; EH unwind; `longjmp`; a
mutant pass that violates the fold discipline (fold without constraint) must be
caught.

### 7.5.1 The executable prototype already run for this proposal

The machine of `02` was transcribed into a small executable prototype
(`work/review/esc.py`, output `work/review/esc-run.txt`) that enumerates **all**
co-location partitions of the frame objects, filters them by M1 (`MayOverlap`)
and M2 (constraints/`distinct`), executes the catalogue programs under every
admissible placement, and checks that no execution observes two values for one
pair and that folded constants agree. Results (all as specified):

| program | ESC | today's model (mutant) |
| --- | --- | --- |
| `#45725` disjoint ranges | no fold; both layouts consistent | lifetime-blind fold: the merged layout observes `{false, true}` — the miscompile, reproduced |
| 7zip self-assignment (overlapping ranges) | fold + constraint; exactly one admissible layout; consistent | fold + merge observes `{false, true}` |
| `#132085` (overlapping ranges + store) | one admissible layout; the store cannot clobber; consistent | merge + fold lets the store clobber a live object |
| `#169361` (fold, then dead overlap deleted) | the fold inserts the constraint; deleting the block keeps separation; consistent | the constant is unprotected once the overlap is deleted |
| `#230810` (exposure across a refresh) | access through the stale exposure is UB | (same by construction) |
| loop-local stale token | UB | (same) |
| rust#107975 disjoint scopes | both layouts consistent (`icmp` and integer views agree) | — |

The prototype's "today" mutant is exactly the current pipeline's behaviour
(`foldAllocaCmp`/`haveNonOverlappingStorage` plus stack coloring without M1);
the ESC runs show every catalogue case consistent under every admissible
placement, and the fold discipline holding.

A second prototype (`work/review/esc_rules.py`, output
`work/review/esc-rules-run.txt`) validates the three rules the audits forced
into the model, each with an explicit mutant counterexample showing the rule is
*necessary*:

| rule | mutant behaviour | ESC |
| --- | --- | --- |
| shrink an observed object's range (`02` §2.6.3) | behaviours grow `{false}` → `{false, true}` | shrink forbidden; stays `{false}` |
| merge two overlapping objects (`02` §2.6.4) | a load flips `0` → `1` | merge forbidden by `¬MayOverlap`; stays `0` |
| inlining a cross-frame comparison without a constraint (`02` §2.6.6) | `{false}` → `{false, true}` | constraint inserted; stays `{false}` |

The fold-site inventory used by `04` §4.6 was spot-checked against the
checkout: `haveNonOverlappingStorage` (`InstructionSimplify.cpp:2692`, call
:2813), `computePointerICmp` (:2770, :4173), `foldAllocaCmp`
(`InstCombineCompares.cpp:857`), `foldGEPICmp`/`transformToIndexedCompare`
(:652/:608), `isNonEqualPointersWithRecursiveGEP`
(`ValueTracking.cpp:4204`, call :4384), `visitAllocSite`
(`InstructionCombining.cpp:3860`, equality rewrite :3948), and the inliner's
`simplifyInstruction` pruning path (`CloneFunction.cpp:880`,
`CloneAndPruneFunctionInto` :990).

## 7.6 Compiler tests

- `llvm/test/Verifier/frame-*.ll`: one positive and one negative per V1–V5.
- `llvm/test/Transforms/FrameUpgrade/*`: single pair, multi-pair, nested starts,
  unbalanced ends, `#28641`, `#95630`, opaque calls, fallbacks, old bitcode
  with folded comparisons (the `distinct` reproduction).
- `llvm/test/Transforms/InstCombine/frame-icmp.ll`: every fold-matrix row,
  including "fold writes the constraint" and "disjoint pair does not fold".
- `llvm/test/Transforms/Inline/frame-separate.ll`: cross-frame constraints.
- `llvm/test/CodeGen/X86/frame-layout.ll`: `StackColoring` no longer runs;
  packing, alignment, determinism, the `#132085` refusal.
- Corpus: `opt -passes=frame-upgrade,verify` plus the debug checkers over the
  test-suite `.ll`; 100 % acceptance expected.

## 7.7 Measurements that decide acceptance

| Claim | Measurement |
| --- | --- |
| the measured fold survives | inlined self-assignment shapes; `7zip/MyString.h`; branch/code-size deltas |
| no stack regression | frame sizes over llvm-test-suite at `-O2`/`-Os`, with the 8200 B `foo` anchor; the `#143800` bar (0 % exec, 0 % compile, −0.1 % code, −1.4 % stack) as reference |
| no compile-time regression | `-ftime-report` for upgrade/layout and the debug checkers |
| reuse quality | extents per function, frame bytes, number of constraints and of constraints whose folded value died |
| correctness | llubi enumerating mode over the catalogue; Alive2 as a differential filter where expressible (not an authority) |
| sanitizers | ASan/HWASan/MSan runs; `-fsanitize-address-use-after-scope` |
| coroutines | frame-size tests (`#43598`, `#88806`) |
| `#132085`/`#45725` fixed | the dossier's reproductions |

Acceptance order: (1) catalogue consistency in llubi; (2) fold and upgrade
tests; (3) stack/code-size within the bar, with the `#34450` loss quantified;
(4) verifier and debug checkers clean on the corpus.

## 7.8 Definition of done

The model is delivered by this document set; the implementation target is
`llubi` (7.5). Compiler implementation (passes, verifier, backend) is downstream
work whose interfaces are fixed here.
