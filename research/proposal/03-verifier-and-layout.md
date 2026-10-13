# 03 — Verification and Layout

This document specifies what the verifier checks, the algorithms by which the
checks are computed, how the layout decides which sites share storage, and how
the certificate re-checks that decision. All algorithms are stated for an
arbitrary control-flow graph; none of them assumes that scopes are nested, that
a scope has a single exit, or that the graph is reducible.

## 3.1 The verifier rules

### V1, sites

A `frame.local` instruction must carry a type with a fixed, non-zero size, a
power-of-two alignment and a valid address space. `distinct` may appear only on
a root site with such a type, and it is monotone: a pass may add it, never
clear it. Adding `distinct` is a commitment, because the site stops sharing,
so a pass adds it only to preserve a guarantee. Sites of different address
spaces are placed independently and are never related by scope overlap, value
conflicts or renewals.

### V2, ends

The operand of `frame.end` must be exactly the result of a `frame.local`, or
`poison`. A `phi`, `select`, `bitcast`, GEP or `freeze` is rejected, because
the end must identify one scope. Several ends for one site are allowed; a
missing end widens the scope to the function exit and is always well formed.

### V3, one live instance per site

The opener of a site must not be reachable in state `1` of the site's own
three-state reachability. This is the re-entry condition of `01` section 1.3.
When it is violated, the producer must repair the program by adding the missing
ends on the re-entering paths, or by extending the scope so that it is entered
only once, for example by hoisting the opener above a loop and deleting the
ends inside it. The verifier itself never rewrites IR.

### V4, renewals

The operand of `renew` must be a handle of this function or a constant GEP of
one that resolves locally. For every use of the renewal, not just its opener,
every ancestor site must be definitely live, which is checked with the exact
`LiveAt` relation of `01` section 1.3. The renewed extent must lie inside the
parent's extent, and two non-nested sites whose extents share a byte must not
have overlapping scopes, which is the placement rule restated as a structural
condition.

### V5, distinct and the layout certificate

A `distinct` site must be disjoint from every other site in the emitted layout;
the certificate in section 3.3 checks this.

### V6, no mixed modes per storage

A storage may be described either by legacy `llvm.lifetime` markers or by a
site, never by both. Different storages in one module may use different modes,
which lets a frontend migrate one variable at a time; `frame-upgrade` converts
the legacy storages and leaves the sites alone. A module that still contains
markers is converted before the first middle-end pass unless the conversion is
explicitly disabled, in which case the legacy part keeps today's semantics.

## 3.2 The general verification algorithm

The algorithm makes no structural assumption. It uses three passes.

### Pass 1, linear scan

Walk every instruction once. Collect the sites, their ends and their renewals.
Check every shape rule of section 3.1, all of which are local. Record, for each
site, the list of renewal uses whose ancestor chain contains it; those are the
`LiveAt` queries that the next pass must answer. The cost of this pass is
linear in the number of instructions.

### Pass 2, one three-state traversal per site

For each site `s`, run a worklist traversal over pairs of a basic block and a
state in `{0, 1, 2}`, starting from `(entry, 0)`. Processing a pair means
walking the block's instructions in order with a running state, recording the
state at every instruction, applying the site's events (the opener changes `0`
to `1`, any end changes `1` to `2`), and pushing each successor with the final
running state.

The traversal answers all three relations. Re-entry is detected when the opener
is reached with a running state of `1`. `LiveAt` for a recorded position is
true exactly when the set of states recorded at that position is `{1}`; a
state `0` or `2` in the set is a witness path on which the site is not live, and
an empty set means the position is unreachable and no execution visits it.
`Overlap` for two sites is decided afterwards by one membership test each:
`opener(b)` belongs to the set of instructions recorded in state `1` of `a`, or
the symmetric condition holds. This is exact, as proved in `01` section 1.3.

The cost is `O(V + E)` per site, so `O(n · (V + E))` for a function with `n`
sites, with `O(V)` memory per traversal since the traversals run one at a time
and their marks are discarded after the queries are answered. A batched
implementation that keeps a three-bit-per-site vector for every block and runs
the same information as a worklist dataflow costs
`O((V + E) · n / 64)` word operations. There is no per-pair product, no
fixpoint over pairs and no use walking.

### Pass 3, the conflict relation and observability

The conflict relation is computed exactly for the pairs the layout considers.
For a candidate pair, the analysis builds a product automaton over the
instructions that read or write the bytes the two extents would share. The
automaton state records the most recent writer of those bytes, which is one of
"nobody yet", "the first site" and "the second site"; a read through one site
while the other is the last writer is the conflict event. The automaton has
the size of the control-flow graph and is evaluated per candidate pair, at
`O(V + E)` each, with caching inside the pass. A conservative may-liveness
bitset over the sites' accesses can be used as a negative prefilter, since it
can prove that the two sites never hold values in flight at the same point,
but every positive answer is re-checked with the exact automaton.

Observability is computed with the use closure of the handles: an instruction
that compares, converts, captures, stores or returns a handle makes its site
observed. This is a scan of the sites' uses and costs the number of uses.

### The certificate

The layout pass emits, in addition to frame indices, the assignment of extents
to root sites. The certificate re-checks, from the final IR and that
assignment, that every pair of sites whose extents share a byte satisfies the
three placement rules, that `distinct` sites are disjoint from everything, and
that alignment and renewal containment hold. It is a sweep over the extents
sorted by their lower bound: each pair that shares bytes is tested, and each
test is a constant-time lookup after the analyses above. The frame-level rule,
that the activation's frame is disjoint from globals, heap and other live
frames, is a property of the frame allocator and the stack discipline and is
checked there, not by this certificate.

## 3.3 Layout

The layout runs on the final IR and produces the extents. It works as follows.

1. The units are root sites; renewal sites are pinned to their operand's
   address and participate through their root.
2. The roots are ordered deterministically, by decreasing size and then by
   definition order.
3. Each root is placed at the lowest aligned offset whose extent does not
   overlap any already placed root that must be separated from it. A pair must
   be separated when it value-conflicts, when both sites are observed and their
   scopes overlap, or when either is `distinct`. All other pairs may share, and
   the first-fit packing gives them the opportunity to.

The properties of the layout are the following. It cannot fail, because a
fresh extent is always available. It is deterministic, because the order and
the first-fit rule are fixed; placements are semantically free (every valid
placement is a machine behaviour), and determinism is a reproducibility
property. It never narrows a scope. Its quality depends on the packing
heuristic, which is the only knob: correctness is the three rules, which the
certificate re-checks independently of the packing.

## 3.4 The inliner's edits

The inliner applies the closure rule of `02` section 2.4.5 as follows. If the
callee body contains any address observation of a pointer that is not one of
its own sites, the inliner collects all observed caller sites and, for each of
them, deletes the ends that could execute before the inlined region finishes on
some path, so that the scope contains the whole region. Deleting an end is an
extension and is always sound. Moving an opener is never necessary: a handle
used in the callee is defined before the call and therefore dominates the
inlined region. If a site's ends lie in a loop and the extension would keep the
site live without bound, the inliner instead marks the cloned callee sites that
are compared or captured `distinct`, which is coarser but always sound.

## 3.5 Debug and CI checkers

Three checks benefit from instrumentation, because the information they need is
destroyed by the transformation itself.

| Checker | What it does |
| --- | --- |
| `-verify-frame-layout` | Runs the certificate of section 3.2 on the emitted layout. |
| `-verify-frame-shrink` | Instruments scope shrinking: it records the surviving address observations before the edit and re-checks the two conditions of `02` section 2.4.3 afterwards. |
| `-verify-frame-inline` | Records the observed caller sites of an inlining and checks that each was extended or, for the fallback, that the cloned sites were marked `distinct`. |
| `-verify-frame-folds` | Instruments the fold path for tests: it records the pair before each fold and re-checks `Overlap` or offset arithmetic at the end of the pass. It is a test aid, not a correctness mechanism, because a fold keeps no state. |

## 3.6 Producibility

Every verifier rule has a producer-side fallback, so no legal producer is
forced to abandon the model.

| Rule | Fallback |
| --- | --- |
| V1, sites | Keep the allocation in the shared model, or give it the whole-function scope without `distinct`. |
| V2, ends | Delete the scope, which widens it to the function exit. |
| V3, re-entry | Insert the missing ends, or extend the scope so that it is entered once. |
| V4, renewals | Use an independent site instead of a renewal, accepting that the address may change, or extend the parent's scope. |
| V6, mixed modes | Let `frame-upgrade` convert the storage. |

A frontend that cannot compute precise scopes emits the whole-function scope,
which is always correct: the site is live for the entire activation, it never
shares storage, and comparisons against it are not folded.
