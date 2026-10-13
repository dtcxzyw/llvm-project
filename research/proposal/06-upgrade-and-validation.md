# 06 — Upgrade Path and Validation

## 6.1 Input formats

1. **New IR**: `frame.local` / `frame.end` / `renew` / `distinct`; no
   `llvm.lifetime`, no `alloca` for scoped locals.
2. **Legacy IR**: `alloca` + `llvm.lifetime.start/end` (current one-argument
   form); converted by `frame-upgrade` before the first middle-end pass.
3. **Pre-2025 bitcode** (two-argument `lifetime`): `AutoUpgrade` drops the size
   operand; the result is format 2.

**Who runs the upgrade.** `opt`/`llc`/`lli` insert `frame-upgrade` whenever the
module contains `llvm.lifetime` or a scoped local pattern that needs conversion
(the reader records it in a module flag); the clang/rustc pipelines list it
first. `-disable-frame-upgrade` is the explicit escape for tests that want the
legacy path. Legacy IR that is never upgraded keeps today's marker semantics and
today's known inconsistencies: legacy mode is a compatibility window, not a
correctness claim.

## 6.2 `frame-upgrade`

The conversion is per allocation; it never leaves one storage with two
contradictory prescriptions.

1. **Marker-free, entry-block, constant-size `alloca`** → one **entry site**
   (`frame.local` at the entry block, no end): an explicit whole-function
   scope. Correct, never merged, never folded. (No implicit lifetime exists in
   the output.) An address-*unobserved* alloca may instead get a use-region
   synthesis (`07`-style): sites covering the uses, with resets.
2. **Single pair** (`alloca; start; …; end`): the period becomes a site;
   `%r = frame.local` is placed at the start (hoisted to the nearest common
   dominator of the region's uses if the start is conditional — an extension);
   every access inside the region is rewritten to the handle (use closure);
   `frame.end` at the ends. Address-only uses may keep using the handle (same
   address).
3. **Several pairs**: one site per maximal live period **only when the
   allocation's address is unobserved** (no comparison/`ptrtoint`/capture/store
   of any derived pointer). If the address is observed — including the LangRef
   guarantee that a second `lifetime.start` does **not change the address of
   the object** — the conversion emits **one root site covering the whole
   function plus a `renew` per period** (each period gets a fresh token and a
   reset; the root keeps the address stable). This preserves the old
   single-address behavior exactly where it was observable; the root is live
   everywhere, so that allocation loses reuse.
4. **Use reachable from several periods / a pointer crossing a period
   boundary** (`#95630`): collapse to the whole-function root of step 3 (a
   widening), regardless of observability.
5. **Address uses outside every period**: same whole-function root.
6. **Zero-size allocas** are left in the shared model (`alloca`, no scopes):
   they have no bytes and no observable identity.
7. **Dynamic allocas** (runtime size, `stacksave` region, non-entry allocas):
   markers are dropped; the shared semantics is unchanged. Promotion of a
   dynamic alloca to a site follows `05` §5.4 and is only allowed when
   per-instance address identity is unobservable.
8. **Old optimized bitcode**: a comparison may already have been folded by a
   previous compiler under the old "distinct allocas" assumption, with no
   observation left in the IR. The upgrader marks every alloca whose address is
   **still observed** as `distinct`, reproducing the old assumption where it
   still matters. **Residue**: an observation already erased by the old
   compiler cannot be recovered; the alternative (mark *every* static alloca
   `distinct`) would preserve old bitcode exactly but delete all reuse for old
   modules; it is rejected. The residue is confined to IR whose constants came
   from an inconsistent model and has no well-defined behavior to preserve.
9. Drop the `llvm.lifetime` calls; `poison` operands disappear. Textual and
   bitcode IR are converted by the same pipeline pass; `AutoUpgrade`'s per-call
   hooks cannot do the CFG rewriting and are not used.

The conversion widens where it must (steps 3–5) and never narrows a period
without the unobserved precondition; no defined access or address
observation becomes undefined or changes its value.

## 6.3 Deprecation

- `llvm.lifetime.start/end` keep parsing; a deprecation note replaces their
  semantics. Mixing a `frame.local` with lifetime markers on the same storage
  is a verifier error (V6).
- Out-of-tree producers emitting `alloca` (+ markers) keep working through the
  upgrade; producers emitting no markers keep working (entry sites).

## 6.4 `llubi` extension plan (R10)

The machine of `02` is the deliverable and `llubi` is the implementation
target. `llubi` already implements the shared instruction-level provenance
rules; SL adds:

1. **Sites and instances**: a `frame.local` execution creates an instance with
   a fresh token and resets its extent; `frame.end` kills it; `renew` pins the
   address to its operand. `MemoryObject` gains `SiteInstance` and `RootSlot`
   kinds; frames carry `Π`.
2. **Placement**: canonical (the layout's result) and **enumerating** (all
   placements satisfying M1/M2/M3/M4 for small programs); run the catalogue
   under both and check that no execution observes two different values for one
   relation.
3. **Exact relations**: `Overlap`/`LiveAt` are computed by the per-site
   3-state reachability of `01` §1.4; the enumerating mode cross-checks that no
   placement co-locates an `Overlap` pair (M1) and that all folding rules hold.
4. **Access rules**: token liveness, extent bounds, `renew` operands, wildcard
   exposures (`ptrtoint` snapshot / `inttoptr`).
5. **Inlining**: the extension rule (`02` §2.4.5) is part of the transformation
   test: a source program and its inlined target must have equal observation
   behavior.
6. **Cross-activation**: pointers keep `inv`; unwinding pops frames;
   `setjmp` conservative; coroutine suspend preserves state.

Test programs: every reproduction of `research/problem/03` (A1–A7, B1–B5,
C1–C6, D1–D4) under canonical and enumerating placements; `#230810`; stale
loads/stores; same-site stale-vs-fresh comparisons (`eq` true, access denied);
`renew` chains (placement new, unions); `¬Overlap` co-location with resets
(value-safety, L3); the inliner extension rule (a cross-frame comparison that
was false before inlining stays false); a mutant pass that co-locates an
`Overlap` pair must be caught.

## 6.5 Compiler tests

- `llvm/test/Verifier/sl-*.ll`: one positive and one negative per V1–V6,
  including re-entry, non-`LiveAt` renewals, cross-address-space sites,
  mixed-mode modules, zero-size sites.
- `llvm/test/Transforms/FrameUpgrade/*`: single pair, multi-pair, nested
  starts, unbalanced ends, `#28641`, `#95630`, opaque calls, address uses
  outside periods, old bitcode with folded comparisons (`distinct`
  reproduction), auto-insertion / `-disable-frame-upgrade`.
- `llvm/test/Transforms/InstCombine/sl-icmp.ll`: every fold-matrix row,
  including "same root offsets", "different roots with and without `Overlap`",
  `phi`/`select` arms, poison, vectors, foreign storage.
- `llvm/test/Transforms/Inline/sl-scopes.ll`: the extension rule and the
  `distinct` fallback.
- `llvm/test/Transforms/*/sl-effects.ll`: DSE/GVN/MemCpyOpt/LICM/SROA around
  openers, ends, resets, and `renew`.
- `llvm/test/CodeGen/X86/sl-layout.ll`: `StackColoring` no longer runs;
  packing, alignment, determinism, the `#132085` refusal, `renew` pinning.
- Corpus: `opt -passes=frame-upgrade,verify` plus the debug checkers over the
  test-suite `.ll`; 100 % acceptance expected.

## 6.6 Measurements that decide acceptance

| Claim | Measurement |
| --- | --- |
| the measured 7zip fold survives | inlined self-assignment shapes; branch/code-size deltas |
| no stack regression | frame sizes over llvm-test-suite at `-O2`/`-Os`; the 8200 B `foo` anchor; the first-hand 646-function corpus scripts (`work/review/esc_corpus.py` and friends) must be re-run for the exact relation, which can only share *more* than the previous may relation |
| no compile-time regression | `-ftime-report` for upgrade/layout and the per-site reachability (`O(n·(V+E))` per function, `O(1)` queries) |
| reuse quality | bytes per function, number of sites, number of co-located `¬Overlap` pairs |
| correctness | llubi enumerating mode over the catalogue; the mutant co-location pass must be caught |
| sanitizers | ASan/HWASan/MSan runs; `-fsanitize-address-use-after-scope` |
| coroutines | frame-size tests (`#43598`, `#88806`) |
| `#132085`/`#45725` fixed | the dossier's reproductions |

Reference numbers from the previous design's first-hand runs (the exact
relation can only improve the sharing side):

- `foo` (`research/problem/05` §5.1.1): today 8200 B; SL's two-extent layout
  8192 B.
- `#132085`: today `lli` exit 1 with first-use coloring, 0 with it off; SL
  forces separation (no end may move).
- 646-function / 14-module clang `-O2` corpus (previous relation, declared
  scopes): +0.54 %; with the upgrade's use-region synthesis: −2.7 % object
  frame bytes. SL's exact relation removes the over-separation part of the
  first number.

## 6.7 Definition of done

The deliverable is this document set: the operational semantics (`02`), the
verifier and layout (`03`), the fold rules (`04`), the pass/frontend mapping
(`05`), and the upgrade/validation plan (`06`). The implementation target is
`llubi` (6.4); compiler implementation is downstream work whose interfaces are
fixed here.
