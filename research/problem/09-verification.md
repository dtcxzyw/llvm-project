# 09 — Verification of This Dossier

This document records how the understanding in `01`–`08` was checked, which
claims were corrected as a result, and what remains unverified. It is the
"how do we know we understood the problem" companion to the problem documents.

All checks were run on the October 2026 checkout (LLVM 24.0.0git, commit
`80d83b9b810f`, with `clang`, `opt`, `llc`, `lli` from `build/`). The scripts
are in `reproducers/`; recorded outputs are `reproducers/golden-run.txt` and
`reproducers/golden-audit.txt`.

## V1. Claim ↔ source fidelity

Every direct quotation attributed to a person or issue in `01`–`07` was
searched for in `work/deep-research/notes/` and `work/deep-research/
platforms/`. Result: all quotes are present with at most typographic
normalization (quote characters, emphasis markers, elisions). One attribution
error was found and fixed:

- The crossing-branches instability counterexample
  (`if (C) { start A; end A; start B; end B } else { start A; start B; end A;
  end B }`) is **Ralf Jung's**, from rust-lang/rust#107975 (2023-02-22), not
  nikic's and not from #45725. nikic's own counterexample, later in the same
  thread, is the empty-pair sequence. Both are now quoted with the correct
  provenance in `01` §1.4, `06` P2, and `07` Q5.

Two more claims were found to be stated too strongly and were corrected:

- `06` P9/P10 said `address_unpredictable`, `alloc_disjoint` and
  `llvm.provenance.*` were "adopted for heap"; a tree-wide search finds none
  of them. They are now marked as proposals of the 2026 RFC, not implemented.
- `08` had four wrong issue states/dates (#3733 closed 2022-11-24, not 2017;
  #87446 closed; #68746 closed / #68747 open; rust#71416 is about unsized
  locals, not GEP lifetimes).

## V2. Source ↔ code audit (`reproducers/audit.sh`)

28 structural statements of the dossier are checked against the checkout:
LangRef wording (zero-size exception, no distinct-address guarantee, second
start does not change the address, `icmp` = address bits, poison loads,
`ptrtoaddr`, captures section), the verifier message, the two fold predicates
(`haveNonOverlappingStorage` comment and size/offset condition; `foldAllocaCmp`
consistency comment and capture tracker; the PR54002 FIXME), StackColoring
(first-use default, L1–L7 comment, `exposesReturnsTwice`,
`protect-from-escaped-allocas`), the machine-level marker fix
(`isLifetimeMarker` in `isSafeToMove`), the marker consumers (DSE terminator,
MemCpyOpt, PromoteMemToReg `store undef`, CoroFrame, MDA), and clang's
`PR28267` marker suppression.

Result: 28/28 pass. When one of these facts moves, exactly one named check
fails, so the dossier's code anchors are testable rather than prose.

## V3. Executable behaviour suite (`reproducers/run.sh`)

38 cases, all passing, covering every class in `03`:

| Group | Cases | Key results |
| --- | --- | --- |
| The fold | 02–08 | folds identically for overlapping and disjoint lifetimes, ignores escapes, needs known non-zero sizes and offsets within object size; integer comparisons can fold via `ptrtoint`→`icmp` |
| The contradiction | 01 | one execution can call `f(true); f(false)` |
| Markers | 09–13 | empty overlapping pair still removed; the assumed-away overlap path is deleted; dead load is not materialized; DSE kills stores before `end`; second `start` resets contents |
| Verifier | 14–15 | accepts end-without-start, loops, `icmp` after end; rejects non-alloca operands |
| StackColoring | 16–18 | first-use merges overlapping marker regions (exit 1) and lets a live store clobber another live alloca (exit 42); `--stackcoloring-lifetime-start-on-first-use=0` fixes both; marker-only-start is still reused |
| Other objects | 19–20 | `byval`/alloca folds; malloc fold keyed off `allockind`, suppressed by capture |
| Fixed items | 21 | GVN no longer hoists above `lifetime.start` |
| New findings | 22–25 | dynamic allocas + `stackrestore` are unsound without lifetimes; the inliner synthesizes one start and one end per exit; tmiasko's tags only work through the degenerate-slot switch and are deleted by InstCombine; marker-free allocas are never reused at all |
| C/C++ | a3, a4, a5, goto, temporaries, self-assign | equal addresses with folded unequal comparison; C11 integer contradiction; memcmp now consistent; clang suppresses markers for `goto`-bypassed declarations; 32 KiB C++ temporary frame without markers; the 7zip-shape self-assignment check is folded even though both allocas are captured and marked |

Each case's assertion is a statement about *current* behaviour, not a wish:
the suite is a tripwire for the semantic churn documented in `06`.

## V4. Citation-graph traversal

The from/to closure of #45725 was enumerated twice:

- **To**: all issues/PRs linked from the issue body and its 37 comments
  (covered in `08`).
- **From**: the issue timeline's 18 `cross-referenced` events (needs the
  `mockingbird-preview` media type) plus GitHub searches for `"45725"` in
  llvm/llvm-project, rust-lang/rust, rust-lang/unsafe-code-guidelines,
  rust-lang/miri and gcc-mirror/gcc. All 18 are covered; the searches added
  #51912 (already known) and produced no relevant new items.
- One level deeper for #132085, #131927, #169361 and rust#107975 surfaced
  rust#161376 and rust#127003, plus the UCG/Miri sources now listed in `08`.

The method's limits are documented in `08` §8.8 (text search vs. UI links,
PR review comments absent from the dumps, curated Discourse digest, no Rust
Zulip, no Alive2 binary locally).

## V5. Adversarial review (red-team)

Two independent adversarial passes were made over the dossier.

**Falsification of the "no local fix" arguments.** Verdicts:

- The 7zip/`sret` regression argument holds mechanically (both allocas are
  captured, so only the InstSimplify fold can remove the comparison; a
  pointer-argument variant keeps the compare alive), but the *magnitude*
  cannot be measured here (no llvm-test-suite snapshot, no LLVM rebuild).
- The lifetime-aware fold is falsified end-to-end: nikic's empty-pair
  sequence and Ralf's `if (C)` sequence both execute
  (`reproducers/ir/09`, `10`).
- tmiasko's marker-insertion proposal does prevent merging, but only via the
  degenerate-slot switch, and one InstCombine run deletes the inserted tags
  (`reproducers/ir/24*`).
- The suggested "fold only when neither alloca has markers" guard does not
  work: it loses the target optimization (clang emits markers for the C++
  locals in question) and is still unsound for `stackrestore`/dynamic allocas
  (`reproducers/ir/22`).
- Ralf Jung's commitment requirement is violated by live code
  (`reproducers/ir/09`–`10`, `c/a3`–`a4`).
- Several items in `05` §5.9 were fixed or are not reproducible in this
  checkout (#194940/#132952 fixed; LICM store promotion has no live
  reproducer; #34450 is accidentally fixed). The corresponding status notes
  were added to `03`, `05` and `07` so the catalogue distinguishes live
  defects from closed ones.

**Source-graph completeness.** The audit confirmed all 18 incoming
cross-references are covered, found the missing rust/UCG/Miri/Discourse
sources now added to `08`, and identified the systematic limits in §8.8.

## V6. Predictions that held (and one that did not)

Understanding was also tested by predicting behaviour before running it:

- Predicted and confirmed: fold is lifetime-blind; fold doesn't apply beyond
  object size or for zero-size allocas; escapes don't stop InstSimplify but do
  stop `foldAllocaCmp`; DSE kills stores before `end`; marker-only-start is
  reused; marker-free slots are never merged; `byval` folds; the inliner adds
  markers; tags prevent merging.
- Predicted wrongly in the first pass and corrected after inspection:
  `05-malloc-guess-54002` does not fold with a plain `malloc` declaration;
  the fold needs the `allockind` alloc-family attribute, and the exact #54002
  contradiction is blocked by the capture tracker (the case and `05` §5.2.3
  now say so).
- Predicted wrongly: the C++ `memcmp` observation (A5) was expected to still
  fold to false; it is consistent now (`A=0 B=1`).

## V7. Traceability of the executive summary

| Executive-summary claim | Evidence |
| --- | --- |
| Two components assume contradictory things | `audit.sh` checks both code sites; `run.sh` 02–04 vs 16–17 |
| Contradictions are observable in C/C++/Rust | `run.sh` C-A3/A4; Class A reproducers in `03`; rust#107975 (reported) |
| Root cause is a semantic hole, not one bad pass | LangRef audit (no identity/address rules); `07` Q1–Q5; cross-model table in `02` §2.4 |
| Lifetime intrinsics cannot be retrofitted with coherent semantics | `run.sh` 09–15, 24; frontend suppression in `run.sh` C-goto; t/88931; Class D of `03` |
| Expected solution must express static stack allocation, reuse, distinct live addresses, cross-observation consistency, defined EH/sanitizer/upgrade behaviour | requirement list `04`; optimization catalogue `05`; the "what must be expressible" list below |

## V8. What the expected solution must express (checked list)

This is the verified, code-first form of the requirement (details and
examples in `04` and `05`):

1. **Reuse of dead locals** — C block scopes and inlined frames must not grow
   the stack linearly; Julia's experiment shows 46–67% frame reduction is at
   stake (`05` §5.1).
2. **Distinct live objects** — `&s == this` self-assignment, pointer-keyed
   containers, `split_at_mut`-style invariants (`05` §5.2.1, `04` C4).
3. **Cross-observation consistency** — `icmp`, `ptrtoint`, integer
   arithmetic, byte-level copies must agree (`run.sh` 07; `c/a3`, `c/a4`).
4. **Stable, verifier-checkable liveness** — no use-walking, no
   observation-dependent semantics, survives inlining and canonicalization
   (`01` §1.3, `04` R1/C7, `07` Q9).
5. **Defined dead access** — loads poison, stores UB, movement across
   lifetime boundaries well-defined (`05` §5.3, `run.sh` 11–13, 21).
6. **Sanitizer regions** — ASan/memtag need the region structure
   (`05` §5.8, #194940 discussion).
7. **Coroutine frame selection** — address stability across live ranges
   (`05` §5.6).
8. **EH / setjmp / dynamic allocas** — landing pads, `returns_twice`, VLAs
   (`04` C8/C9, `run.sh` 22).
9. **Upgrade path** — old bitcode/frontends keep working (`04` C12,
   #153917/#185646).

## V9. Residual uncertainty

- No Alive2 binary is available locally; its model is cited from the issue
  comments and not re-run. The three-way disagreement table in `02` §2.4
  therefore mixes first-hand backend observations with reported tool
  behaviour.
- No rustc is installed; Rust examples are reproduced at the IR/C level and
  otherwise cited from tracked issues. Miri's model is documented from its
  issue tracker, not executed.
- The measured costs (7zip regression, Julia numbers, Ralender's prototype,
  #131927 benchmarks) are reported figures; only the 32 KiB C++ frame was
  re-measured locally (32768 bytes, matching).
- The current tree is X86-only, so SystemZ cases (#126252/#99887) are not
  reproduced.
- Design proposals (P5, P6, P8, P12 in `06`) have no implementation to test;
  the dossier records their open problems rather than verifying them.
