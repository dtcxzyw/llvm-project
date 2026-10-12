# Reproducer suite and source audit

This directory turns the dossier's claims into executable checks against a
local LLVM checkout. It has three parts:

| File | What it does |
| --- | --- |
| `run.sh` | Runs 38 behavioural cases (`ir/`, `c/`, `cpp/`) with `opt`, `llc`, `lli` and `clang` and asserts the documented behaviour. |
| `audit.sh` | Checks 28 structural statements about the implementation against the source tree (file paths, comments, defaults, conditions). |
| `golden-run.txt`, `golden-audit.txt` | Recorded output of both scripts on the checkout this dossier describes (LLVM 24.0.0git, October 2026). |

Run with:

```console
$ ./run.sh                # defaults to /llvm/build
$ ./run.sh /path/to/build
$ ./audit.sh              # defaults to /llvm (monorepo root)
```

## What each case proves

### IR cases (`ir/`)

| Case | Proves |
| --- | --- |
| `01-45725-two-observations` | The canonical contradiction: one execution calls `f` with two different values even though the source can only produce equal pairs. |
| `02/03-fold-blind-{overlap,disjoint}` | The fold is lifetime-blind: overlapping and disjoint lifetimes produce the same constant. |
| `04-fold-escaped` | The InstSimplify fold ignores escapes (unlike `folderAllocaCmp`). |
| `05-fold-offset-beyond-size` | The fold additionally requires the offset distance to be within the object size. |
| `06-zero-size` | Zero-sized allocas are the documented exception and do not fold. |
| `07-ptrtoint-vs-icmp` | The pointer comparison folds while the integer comparison on the same two addresses survives. |
| `08-foldalloca-unescaped` | `foldAllocaCmp` folds an alloca that has no other uses, and does not fold an escaped one. |
| `09-empty-pair-removal-131927` | InstCombine deletes the empty overlapping prefix pair, removing the only overlapping lifetime region. |
| `10-assume-dead-path-169361` | The assumed-away path (the only overlapping-lifetime region) is deleted by the pipeline. |
| `11-load-after-end` | A load after `lifetime.end` is left as a load: its semantics is "returns poison". |
| `12-store-before-end-dse` | DSE removes stores before `lifetime.end`. |
| `13-start-resets-contents` | A second `lifetime.start` resets contents; the store before it is dead. |
| `14-verifier-unbalanced-markers` | The verifier accepts end-without-start, markers in loops, and `icmp` after end. |
| `15-verifier-phi-marker` | The verifier rejects a marker whose operand is not a single alloca definition. |
| `16/17-stackcoloring-*-132085` | With the default first-use semantics, two overlapping lifetimes share a slot (`icmp` says equal) and a store to a live alloca clobbers another live alloca; `--stackcoloring-lifetime-start-on-first-use=0` fixes both. |
| `18-marker-only-start` | Julia-style marker-only-start allocas are still reused by StackColoring. |
| `19-byval-vs-alloca` | `byval` argument storage is assumed disjoint from allocas and globals. |
| `20-malloc-guess-54002` | The unescaped-allocation fold exists (isolated case) but is suppressed when the pointer escapes into another observer; it keys off the `allockind` attribute. |
| `21-gvn-hoist-194940` | GVN no longer hoists a load above its own `lifetime.start` (the fix for #194940 is in this checkout). |
| `22-stackrestore-dynamic` | Unrelated to lifetimes: dynamic allocas with `stacksave`/`stackrestore` are folded unequal although the run-time addresses are equal. |
| `23-inliner-adds-markers` | The inliner adds lifetime markers to inlined allocas that had none: one start but one end per exit path (2 starts, 4 ends in the two-call-site example). |
| `24*-tag-proposal` | Baseline slots merge; inserted tags prevent the merge via the degenerate-slot switch; one InstCombine run deletes the tags. |
| `25-marker-free-no-merge` | Marker-free allocas are never reused by StackColoring (L1). |

### C/C++ cases (`c/`, `cpp/`)

| Case | Proves |
| --- | --- |
| `c/a3-scoped-locals.c` | Two scoped locals print the same address while the folded comparison says "not equal". |
| `c/a4-integer-consistency.c` | The end-to-end C11 contradiction: `p.x != p.y` but `p.x - p.y == 0` and the integer equality predicate holds; `-O0` is consistent. |
| `c/a5-memcmp.c` | The address bytes compare equal (`memcmp == 0` is true); the 2019 report had this comparison folded to false, it is consistent now. |
| `c/goto-over-scope.c` | Clang suppresses lifetime markers for variables bypassed by `goto` (PR28267); the inlined copy in `main` has markers. Inlining changes the marker structure of the same source variable. |
| `cpp/self-assignment.cpp` | The 7zip-style `&s == this` check is folded away in the optimized pipeline. |
| `cpp/self-assignment-escaped.cpp` | The measured shape: both allocas captured and both marked, yet the check is folded (only the unconditional InstSimplify assumption can do that). |
| `cpp/temporaries.cpp` | C++ temporary argument copies produce a 32 KiB frame and get no lifetime markers. |
| `cpp/coroutine.cpp` | Coroutine frame selection input; compiles to show marker-based placement can be inspected. |

## Reading the results

The scripts assert current behaviour, not desired behaviour. A failure means
the behaviour the dossier documents has changed — which is useful information
in itself (the semantics have churned repeatedly; see `../06-history-and-proposals.md`).
The recorded outputs were produced on the October 2026 checkout; newer LLVMs
may legitimately fail some cases.
