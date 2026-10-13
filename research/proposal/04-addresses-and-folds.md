# 04 — Addresses, Folds and Identity

This document defines the address algebra of the model, states exactly when a
pointer comparison may be replaced by a constant, proves that these folds are
stable, and maps every class of the bug catalogue to its outcome.

## 4.1 The address algebra

Every pointer that involves a site resolves syntactically to a pair of a root
site and a constant offset. The resolution walks SSA edges only, never memory
and never calls.

```
resolve(p):
  if p is the result of frame.local T with no renew operand: (site, 0)
  if p is the result of frame.local T with renew(q):
        resolve(q), because a renewal has its operand's address
  if p is a bitcast or an identity ptrmask of q: resolve(q)
  if p is a getelementptr or llvm.ptradd of q by a constant k:
        (root, off + k) for every (root, off) of resolve(q)
  if p is a phi or select whose arms all resolve:
        the union of the arms' resolutions
  otherwise: unknown, which is called foreign
```

The address of a resolved pointer is `Π(root).lo + off`. Renewals never
introduce a root of their own, so the algebra has exactly two interesting
shapes: two pointers of one root, which compare by offsets, and two pointers of
different roots, which compare by the placement and about which the model
proves facts only when the scopes overlap.

## 4.2 When a comparison folds

The following table is the complete fold rule. In the table, `p` and `q` are
the compared pointers, `r1` and `r2` are the roots they resolve to, `o1` and
`o2` their offsets, and the in-bounds condition means that both derived
pointers lie strictly inside their sites' extents, with no one-past-the-end
case.

| Case | `icmp eq` | `icmp ne` | Relational | What justifies it |
| --- | --- | --- | --- | --- |
| Same root, same offset | `true` | `false` | By offsets | One address, pure arithmetic |
| Same root, different constant offsets | `false` | `true` | By offsets | One contiguous extent |
| Different roots, `Overlap` holds, both in bounds | `false` | `true` | No fold | The comparison observes both sites, so the identity rule separates them in every placement |
| Different roots, `Overlap` does not hold | No fold | No fold | No fold | The placement may co-locate them, and the language does not require otherwise |
| Either site `distinct` | `false` | `true` | No fold | The attribute forces separation from everything, in bounds |
| Against a global, a live heap allocation with allocation disjointness, or a dynamic allocation | `false` | `true` | No fold | The permanent cross-class facts, in bounds |
| Against `byval`, `sret` or another foreign pointer | No fold | No fold | No fold | Deferred to inlining, where the comparison becomes one between sites of a single function |
| `poison` operand | `poison` | `poison` | `poison` | Shared model |
| `phi` or `select` arms | Fold only when every arm agrees by the rows above | Same | Same | A path-dependent answer is not a constant |
| `ptrtoint`-based comparison | Re-fuse to the address comparison and apply the rows above, provided the re-fused pointers are in bounds | Same | Same | Both sides read the same placement |
| Out of bounds or one-past-the-end | No fold | No fold | No fold | The separation protects extents, not their neighbourhoods |
| Zero size or vectors of pointers | No fold across sites | No fold | No fold | No constant fact per lane or per empty object |

Two properties of the table deserve emphasis. The first is that a fold never
creates an instruction and never creates a fact that other passes must
maintain. The second is that folds happen exactly under the condition that the
project requires: a comparison of two sites folds to `false` when their scopes
can overlap and does not fold when they cannot. Non-overlapping pairs remain
unfolded, which is what allows the layout to co-locate them.

## 4.3 Why folds are stable

Folds are stable for the following reason, which is proved as Lemma 4 in `02`.
A fold of two different roots uses `Overlap` and is sound because the
comparison observes both sites, so the identity rule separates them in every
placement. If that comparison is later deleted, one of two situations holds.
If another instruction still observes both sites, both are still observed, and
the identity rule still forces the pair apart, because `Overlap` is a property
of the scopes and the scopes of observed sites cannot be shrunk. If no
observation survives, then no channel remains through which an execution can
relate the two addresses, so the constant cannot be contradicted. The same
argument covers the deletion of a whole block that contained the only overlap,
the deletion of an empty scope pair, and the merging of two sites that have
become unobserved.

The shrink precondition is the only place where an observation matters for
stability. A transformation may not end a scope earlier when the site is
observed, because that could remove an overlap on which a surviving comparison
relies. For unobserved sites, no such comparison exists, so the shrink is free.
This is exactly Ralf Jung's monotonicity rule, expressed as a local rewrite
condition.

## 4.4 Consistency of all channels

Because one placement is chosen per activation and no fold introduces state,
all channels that can observe an address relation agree. `icmp` reads the
addresses; `ptrtoint` and `ptrtoaddr` yield the same addresses as integers;
integer arithmetic and comparison operate on those integers; `memcpy` and
`memcmp` of pointer bytes move and compare the same bytes; hashing a pointer
hashes the same integer; an opaque callee sees the same placement through the
handles it receives; and repeated evaluation in a loop sees the same placement
again. The old failure mode, in which a direct comparison and an out-of-line
comparison could disagree, is excluded because the identity rule separates the
pair in the placement, and the fold is a fact about that placement.

## 4.5 The catalogue, class by class

The classes are those of `research/problem/03`.

| Class or item | Outcome in this model |
| --- | --- |
| A1, `#45725` | The scopes cannot overlap, so nothing folds and every channel reads the same placement. The mixed printout of the old model is impossible. |
| A2, rust#107975 | Same as A1: disjoint scopes may share, and pointer and integer observations agree. |
| A3 to A5, arithmetic and `memcmp` idioms | One placement, so the channels agree. |
| A6, `#60696` | `ptrtoint` values and re-fused comparisons read the same facts. |
| A7, `#34450` | No fold against arbitrary pointers is performed, so the scanning loop finds the real address. |
| B1, `#132085` | The values are live simultaneously, so the value rule separates the objects; the first-use shrink does not exist in this model. |
| B2, `#126252` and `#99887` | The layout never remaps addresses, and dead-store elimination cannot change address facts. |
| B3, `#95630` | A comparison whose scopes have ended reads the placement; no fold claims more. |
| B4, `#57725` | `ptrtoint` round trips move bytes of one placement. |
| B5, loop-invariant motion past ends | Comparisons may move freely; a store leaving a scope is undefined behaviour and is prevented. |
| C1, `#131927` | Deleting an empty scope pair is a shrink, allowed only under the conditions of `02` section 2.4.3. Folds are unaffected. |
| C2, `#169361` | A block that never executes does not make the scopes overlap; if the overlap is real, the fold is exact and deleting the block cannot contradict it. |
| C3, `#194940` and `#132952` | Loads hoisted out of a scope are poison. |
| C4, `#51838` | Store promotion must query liveness, because a store outside a scope is undefined behaviour. |
| C5, `#66403` | `MemCpyOpt` extends scopes; it does not insert ends inside loops. |
| C6, pass-order sensitivity | The facts are functions of the final IR, and no IR state depends on the order of passes. |
| D1, `#28641` | A declaration bypassed by `goto` gets the whole-function scope. |
| D2, inlining | The closure rule of `02` section 2.4.5 preserves cross-frame facts. |
| D3, C++ temporaries | One site per full expression; the former blocker disappears. |
| D4, Julia | The frontend declares use-region scopes, and the backend never shrinks them. |
| E, adjacency cases `#51912`, `#13879` | Excluded by the in-bounds condition; behaviour is consistent at run time. |
| E, `#54002` | A heap-side consistency issue and out of scope; this model supplies the stack half. |
| E, `#37090` | Sites have stable addresses, and observations pin the relations that the source guarantees. |
| E, `#141892` | The poison-load rule is preserved, so speculation remains legal. |
| E, stack-size wishes | Reuse follows value liveness and visibility, as measured in `06`. |
| E, `#46103` | The layout mutates no IR. |
| E, `#167733` and `#151785` | The end takes the handle directly, as required by V2. |
| E, `#211179` | Scope instructions need no machine-level motion. |
| E, `#191909` | A new lifetime is a new token, and the model does not depend on byte reset. |
| E, `#160640` and `#149310` | A pass that cannot keep a scope widens it instead of dropping a fact. |
| E, `#196468` and `#196542` | The placement is fixed, and `returns_twice` is handled conservatively. |
| E, `#16467` | Handles are direct and there is no marker matching. |
| F, `#3733`, `#10493`, `#47253` | Reuse is the layout over scopes and values; no inliner-specific allocation merging is needed. |
| `#230810` | Exposures record instance tokens, and a dead integer admits nothing. |

## 4.6 Implementation notes

The fold rules have a single implementation point. Every pointer comparison
that produces a constant goes through a resolver that computes the root and
offset as in section 4.1, and then through the table of section 4.2. The
pointer-simplification path in `InstructionSimplify` (`computePointerICmp`,
`haveNonOverlappingStorage`, `isKnownNonEqual` and
`isNonEqualPointersWithRecursiveGEP`) is reduced to that resolver plus an
`Overlap` query, so the two-mode discipline of earlier designs is unnecessary:
there is no state to write, and read-only analyses may fold. The
`foldAllocaCmp` guess against arbitrary values is deleted. The GEP-versus-GEP
helpers become the same-root arithmetic rule. The inventory of comparison fold
sites compiled for earlier variants is in `work/review/fold-sites.md`, and its
mapping onto the rows above is one-to-one; every site becomes a pure
simplification, and none of them inserts an instruction.
