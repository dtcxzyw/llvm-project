# 06 — Upgrade Path and Validation

This document defines how existing IR is converted into the new representation,
how the old intrinsics are deprecated, how `llubi` is extended to implement and
check the model, which tests the implementation must pass, and which
measurements decide acceptance.

## 6.1 Input formats

There are three input formats. New IR contains `frame.local`, `frame.end`,
`renew` and `distinct`, and no `llvm.lifetime`. Legacy IR contains `alloca`
together with the current one-argument `llvm.lifetime.start` and
`llvm.lifetime.end`, and is converted by `frame-upgrade` before the first
middle-end pass observes it. Pre-2025 bitcode contains the two-argument
lifetime form; `AutoUpgrade` already removes the size operand, after which the
module is in the second format.

`frame-upgrade` is inserted automatically rather than left to the user. The
`opt`, `llc` and `lli` tools prepend it whenever the module contains lifetime
markers, which the reader records in a module flag, and the clang and rustc
pipelines list it first. The `-disable-frame-upgrade` option is the explicit
escape for tests that want the legacy path. Legacy IR that is never upgraded
keeps today's marker semantics, including today's known inconsistencies, and
that mode is a compatibility window rather than a correctness claim.

## 6.2 The conversion

The conversion proceeds allocation by allocation and never leaves one storage
with two contradictory prescriptions.

An `alloca` in the entry block with a constant size and no markers becomes a
site whose opener sits in the entry block and which has no end, so its scope is
the whole function. This is explicit: the model has no implicit lifetime.

An `alloca` with a single pair of markers becomes a site whose opener is placed
at the start marker, hoisted to the nearest common dominator of the region's
uses when the start is conditional, and whose ends are placed at the end
markers. Every access that lies inside the region is rewritten to the handle;
address-only uses may keep using the handle, because the address is the same.

An `alloca` with several pairs is handled by the observability of its address.
If the address is never observed, the conversion emits one site per maximal
live period, and the layout is free to share storage among them. If the address
is observed anywhere, the conversion emits one root site whose scope covers the
whole function and one renewal per period, because the LangRef guarantees that
a second `lifetime.start` does not change the address of the object. The
renewals give each period a fresh token, and the root preserves the address.
The cost is that the root is live everywhere and therefore never shares, which
is the price of preserving the address guarantee.

A use that is reachable from several periods, or a pointer that crosses a
period boundary, collapses the allocation to the whole-function root, because
there is no way to attribute the use to one period.

An `alloca` outside the entry block, with a run-time size, or inside a
`stacksave` region is a dynamic allocation. Its markers are dropped and its
shared semantics is unchanged.

Zero-size allocas stay in the shared model, because they have no bytes and no
observable identity.

Old optimized bitcode may already contain comparisons that a previous compiler
folded under the old assumption that allocas always have distinct addresses,
with no observation left in the IR. The upgrader marks every alloca whose
address is still observed as `distinct`, which reproduces the old assumption
wherever it still matters. A comparison that the old compiler already erased
cannot be recovered, and that residue is an explicit boundary: it is confined
to IR whose constants came from an inconsistent model and which therefore has
no well-defined behaviour to preserve. Marking every alloca `distinct` would
preserve the old bitcode exactly, but it would delete all reuse for old
modules, and that alternative is rejected.

The conversion widens where it must, in the multi-period and cross-period
cases, and it never narrows a period without the unobserved precondition. No
defined access and no address observation changes its meaning.

## 6.3 Deprecation

`llvm.lifetime.start` and `llvm.lifetime.end` keep parsing, but their semantics
is replaced by a deprecation note. A `frame.local` whose storage still carries
lifetime markers is a verifier error, as described by rule V6 in `03`.
Out-of-tree producers that emit `alloca` with or without markers keep working
through the upgrade.

## 6.4 Extending llubi

The machine of `02` is the primary deliverable, and `llubi` is the
implementation target. `llubi` already implements the shared provenance rules
for pointers, `ptrtoint`, `inttoptr` and comparisons, so the work is the
stack-specific layer.

First, `MemoryObject` gains a site kind with an instance token and a root slot
with an extent. Each execution of `frame.local` creates an instance and resets
nothing, because the model has no reset; each execution of `frame.end` ends
the instance and its descendants.

Second, `llubi` implements the placement choice. In its canonical mode it uses
the layout's result. In its enumerating mode, intended for small programs, it
enumerates all placements satisfying the value, identity, exposure, `distinct`
and frame rules, runs the program under each, and checks that no execution
observes two different values for one address relation and that every folded
constant agrees with every admissible placement.

Third, it implements the exact relations of `01` section 1.3 with the
three-state traversal, and the value relation of section 1.4, so that the
enumerating mode can verify the rules directly instead of trusting the layout.

Fourth, it implements `renew`, including the requirement that the parent is
live at every use, and the wildcard rules through the exposure map.

The test programs must cover every reproduction of `research/problem/03`,
including the classes A1 to A7, B1 to B5, C1 to C6 and D1 to D4, under both
canonical and enumerating placements. They must also cover `#230810`, stale
loads and stores, comparisons of two instances of one site, renewal chains
including placement new and union members, the sharing of unobserved value
disjoint sites, the C5 case in which escaped objects are coalesced and compared
after their scopes, and the inliner's closure rule. A mutant pass that
co-locates a value-conflicting pair, or an observed pair with overlapping
scopes, must be caught by the enumerating mode.

## 6.5 Compiler tests

The verifier tests must include one positive and one negative case for each of
V1 to V6, including re-entry, renewal without a live parent, cross-address-space
sites, mixed-mode modules and zero-size sites.

The upgrade tests must cover a single marker pair, several pairs with observed
and unobserved addresses, nested starts, unbalanced ends, `#28641`, `#95630`,
opaque calls, uses reachable from several periods, old bitcode with folded
comparisons, the automatic insertion of the pass and the disable option.

The fold tests must cover every row of the table in `04`, including the same
root offsets, different roots with and without overlap, `phi` and `select`
arms, `poison`, vectors, foreign storage and the in-bounds condition.

The inlining tests must cover the closure rule, the `distinct` fallback and
exit-path ends. The memory tests must cover dead-store elimination, GVN,
`MemCpyOpt`, LICM and SROA around scope instructions. The code generation tests
must cover the layout, alignment, determinism, the `#132085` refusal and
renewal pinning.

Finally, a corpus run must convert and verify the test suite with
`opt -passes=frame-upgrade,verify` and the debug checkers, with a hundred
percent acceptance expected.

## 6.6 What decides acceptance

| Claim | Measurement |
| --- | --- |
| The measured self-assignment fold survives | Inlined self-assignment shapes, branch counts and code size |
| No stack regression | Frame sizes over the test suite at `-O2` and `-Os`, with the 8200-byte `foo` anchor, and the first-hand corpus scripts under `work/review/` adapted to the value rule |
| No compile-time regression | `-ftime-report` for the upgrade, the layout, the three-state traversals and the value analysis |
| Reuse quality | Bytes per function, number of sites, number of sharing pairs, distribution of observed and unobserved sites, and the exact conflict relation between every sharing pair |
| Correctness | `llubi` enumerating mode over the catalogue, and the mutant pass described in section 6.4 |
| Sanitizers | ASan, HWASan and MSan runs with `-fsanitize-address-use-after-scope` |
| Coroutines | Frame-size tests, including the `#43598` and `#88806` shapes |
| The catalogue is fixed | The reproductions of `#45725` and `#132085` |

Some reference numbers from earlier first-hand runs remain useful as
orientation. The `foo` example of `research/problem/05` compiles to 8200 bytes
today, and its layout under this model has two extents. The `#132085`
reproduction exits with status one under today's first-use colouring and with
status zero when the colouring is disabled. A 646-function, 14-module corpus
of `clang -O2` output measured frame growth of 0.54 percent with declared
scopes alone and a reduction of 2.7 percent with use-region synthesis under an
earlier relation. Those scripts must be adapted to this model and re-run before
the corresponding claims are treated as measured.

## 6.7 Definition of done

The deliverable is this document set: the model in `01`, the operational
semantics in `02`, the verification and layout algorithms in `03`, the fold
rules in `04`, the optimizer and frontend mapping in `05`, and the upgrade and
validation plan in `06`. The implementation target is `llubi`; the compiler
implementation is downstream work whose interfaces are fixed by these
documents.
