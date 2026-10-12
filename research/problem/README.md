# Understanding the Alloca / `llvm.lifetime` Semantic Problem

This directory contains a research dossier about the longstanding LLVM semantic
problem around statically allocated stack variables: the `alloca` instruction
and the `llvm.lifetime.start` / `llvm.lifetime.end` intrinsics.

The dossier deliberately stops at **understanding the problem**. It does not
propose a solution. Its purpose is to make it possible to judge candidate
designs by (a) stating precisely what the current model does and why it is
self-inconsistent, and (b) cataloguing the optimizations, frontend patterns and
language rules that any replacement must be able to express.

Primary source data (crawled GitHub issues/PRs, Discourse threads, etc.) is kept
under `work/deep-research/` (gitignored). This directory holds the durable,
distilled results.

Status: research snapshot as of October 2026 (LLVM main branch in this
checkout). Issue numbers are `llvm/llvm-project` issues unless prefixed
otherwise (`rust#` = `rust-lang/rust`, `UCG#` =
`rust-lang/unsafe-code-guidelines`, `bz` = `llvm-bugzilla-archive`).

## Executive summary

1. **Two LLVM components assume contradictory things about alloca addresses.**
   InstSimplify folds `icmp eq` of two distinct allocas to `false`, assuming
   that distinct live allocations have distinct addresses (this assumption is
   not written down in LangRef). StackColoring *reuses* the storage of allocas
   whose live ranges appear disjoint, so two such allocas empirically do have
   the same address at run time. Both behaviors are "load-bearing": the fold is
   needed for C++ self-assignment checks through `sret`/NRVO, and coloring is
   needed for stack size in inlined code. Neither can simply be turned off —
   see `05-optimizations-to-preserve.md`.

2. **The observable result is self-contradictory behavior in C, C++ and safe
   Rust**: two equal integers compare unequal, the same comparison evaluated
   twice yields different results, and `a == b` disagrees with
   `(uintptr_t)a == (uintptr_t)b`. See `03-miscompilation-catalog.md` for the
   catalogue of reproductions (LLVM #45725 has a 37-comment history; Rust
   tracks it as an unsoundness bug in `rust#107975`; GCC has the same bug in
   GCC PR 119472).

3. **The root cause is a semantic hole, not a single bad transform.** LangRef
   defines `icmp` on pointers as comparing address bits (`ptrtoaddr`), and
   `ptrtoint`/integer arithmetic as ordinary integer semantics, but it never
   defines (a) whether an allocation has an identity beyond its address, (b)
   which addresses an allocation occupies, (c) when addresses may be reused or
   re-randomized, or (d) when a pointer value stops being usable. Every pass is
   free to make its own assumption, and different passes do.

4. **`llvm.lifetime.start/end` cannot be retrofitted with coherent semantics**
   (consensus position in #45725): understanding the semantics of an alloca
   requires walking all uses for its markers; the verifier does not enforce, and
   cannot cheaply enforce, well-formedness; markers can be moved, deleted,
   duplicated, or hidden from the consumers that rely on them; lifetimes cannot
   express "this pointer remains comparable until a later point" (which is what
   `icmp` needs), only "memory accesses are UB outside this region"; and the
   late backend pass that consumes them *shrinks* the live ranges, so the
   invariant "overlapping lifetimes ⇒ disjoint addresses" is violated even in
   code where the markers overlap by construction (#132085).

5. **The expected solution must express at least**: static stack allocation on
   entry (no stack growth at run time), storage reuse for non-overlapping
   lifetimes including across inlining, distinct addresses for allocations that
   are *simultaneously live and observable*, consistency of address bits across
   all observations (`icmp`, `ptrtoint`, integer arithmetic, memory), and
   defined interaction with EH, coroutines, sanitizers, and existing IR
   (upgrade path). The hard part is that "live" must be derivable from the IR
   *syntactically* (verifier-checkable), stable under optimization, and not
   dependent on code that may never execute (#169361). See
   `04-constraints-and-requirements.md`.

## Documents

| File | Contents |
| --- | --- |
| `01-problem-statement.md` | The precise problem: the contradictory assumptions, the semantic hole, why "obvious" fixes fail. |
| `02-semantics-status-quo.md` | What LangRef, the verifier, Alive2/Miri and the relevant passes actually say and do today (LLVM 21/22-era main). |
| `03-miscompilation-catalog.md` | Every known reproducer class with C/C++/Rust code, expected vs. observed, and which pass interaction causes it. |
| `04-constraints-and-requirements.md` | The requirement list distilled from the issue discussion, with sources; includes frontend/ABI constraints. |
| `05-optimizations-to-preserve.md` | Catalogue of optimizations that depend on the current model, with code examples; what breaks if each is removed. |
| `06-history-and-proposals.md` | Timeline 2009→2026 of the design space, including rejected proposals and the reasons they were rejected. |
| `07-open-questions.md` | Unresolved semantic questions and the explicit positions of the participants. |
| `08-sources.md` | Index of every issue/PR/discussion read for this dossier, with one-line relevance notes and the coverage method/limits. |
| `09-verification.md` | How the dossier was verified: quote/code audits, the 38-case reproducer suite, citation-graph traversal, adversarial review, and residual uncertainty. |
| `reproducers/` | Executable verification: `run.sh` (38 behavioural cases), `audit.sh` (28 source claims), recorded golden outputs. |

## How this research was done

- Crawled and read (via the GitHub API, with local caching under
  `work/deep-research/`) all issues linked from or to LLVM #45725, plus the
  results of systematic GitHub searches for related terms (`lifetime
  intrinsics`, `stack coloring`, `alloca icmp`, `distinct addresses`,
  `stackcoloring-lifetime-start-on-first-use`, etc.). The full source list is
  `08-sources.md`; raw issue dumps (body + all comments) are in
  `work/deep-research/notes/`.
- Read the current LangRef, verifier, and the implementations of InstSimplify,
  InstCombine, StackColoring, DSE, GVN/PRE clients and related passes in this
  checkout, plus the git history of the relevant semantic decisions
  (2013 foldAllocaCmp, 2016 lifetime-start-on-first-use, 2021 LangRef lifetime
  specification, 2025 `#149310`/`#150248`, 2025 `#157852`).
- Re-ran the core reproducers with the in-tree build (`build/bin/clang`,
  `opt`, `lli`): the #45725 IR, the #43687 integer case, the #132085
  StackColoring case and the C11 integer-arithmetic case all still reproduce;
  see the "First-hand verification" section of `03-miscompilation-catalog.md`.
- Collected external platform coverage with dedicated searches and
  quote-level digests (all under `work/deep-research/platforms/`):
  - LLVM Discourse: 48 threads read in full (semantics debates t/25721,
    t/44430, t/57244, t/72697, t/91106, …), `discourse-llvm.md`;
  - Rust community: Rust Internals (the 2015 "Comparing dangling pointers"
    thread), users forum, UCG issues, r/rust, GCC Bugzilla,
    `rust-community.md`;
  - language rules: C99–C23, C++20/C++29 working drafts (incl. CWG 2822),
    WG14 TS 6010, Rust Reference/std/Miri, GCC `-fstack-reuse`,
    `language-rules.md`;
  - LLVM chat and mailing lists: there is **no LLVM Zulip** (real-time chat
    moved to Discord in 2019 and is not publicly archived); the llvm-dev
    mailing lists were searched and their digest is `zulip-llvm.md` (file name
    kept for continuity). The 2020-12→2021-02 "lifetime.start/end"
    mailing-list thread adds the "lifetimes may only change if that does not
    add new observable behavior" formulation, quoted in `04`.
- Known coverage limits: Phabricator reviews (D18827, D93376, D94002, D74094,
  …) were not read directly, only as quoted in the issues/discourse digests;
  the Rust Zulip requires login and is not publicly searchable; LLVM Discord
  history is not publicly archived; live `alive2.llvm.org` links were not
  re-run (they are cited as reported); GitHub PR review comments are not part
  of the raw dumps. See `08` §8.8 for the full list.
- A verification round (October 2026) re-read all of the above, audited the
  quotes and code anchors, ran a 36-case reproducer suite and two adversarial
  reviews, and corrected several attributions and stale statuses; the results
  are in `09-verification.md` and `reproducers/`.
