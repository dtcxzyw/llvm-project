# Proposal: Address-Group Semantics (AGS)

*Complete design document for the replacement of `alloca` + `llvm.lifetime`
in LLVM. Status: selected model of the proposal phase; LLVM 24.0.0git
(October 2026 checkout). All issue numbers are `llvm/llvm-project` unless
prefixed. The problem dossier this builds on is `research/problem/`.*

## 0. One-paragraph summary

The current model has two independent decision points that never meet: the
middle end *assumes* that distinct allocas have distinct addresses
(`haveNonOverlappingStorage`, `foldAllocaCmp`), and the backend *decides*
(shrinkable, best-effort) that allocas with non-overlapping use intervals share
an address (`StackColoring`). Address-Group Semantics removes the hole by
**committing exactly one address fact up front and never coarsening it**: the
**group partition of the function's objects**. Objects in different groups are
guaranteed disjoint storage (their addresses always differ); objects in the same
group *may* share storage, as a per-execution placement choice that every
observation reads. A **live range** is a fresh SSA value with fresh provenance
that grants access to an object's bytes for its activation
(`llvm.frame.range` … `llvm.frame.end`); access outside a live range is poison
(loads) or UB (stores), while *address computation* on dead values stays
defined. Folds read only the committed partition (plus arithmetic and
cross-storage-class axioms), so a fold never creates, changes or consumes an IR
fact, and no later canonicalization can invalidate it. Storage reuse is the
partition itself: the frame size is a function of the committed partition and of
the declared ranges, both of which are in the IR and verifier-checkable.

## 1. The model in twelve lines

1. `alloca` remains the stack **object** declaration (entry block, constant
   size), and gains an optional `group %g` operand. The object carries address
   identity; access rights live elsewhere.
2. `%g = llvm.frame.group()` is a function-scoped token. Its semantics is
   one-way: **objects in different groups never have the same address; objects
   in the same group may or may not**, consistently within an execution.
3. An object may instead be marked **`distinct`** (monotone): it is never
   co-located with any other object.
4. An object with **no** group and no `distinct` is *uncommitted*: the machine
   may co-locate it with any other non-distinct object; no fold may assume
   anything about it. Uncommitted is the state of plain legacy IR.
5. `%r = llvm.frame.range(%obj [, off, size])` opens a **live range**: a fresh
   pointer value with fresh provenance, valid from this instruction until
   `llvm.frame.end(%r)` (or function exit). Re-executing an opener while its
   range is live is UB; the verifier rejects it statically.
6. An object with no range has an **implicit whole-function range**: its own
   pointer is the access handle (this is exactly today's marker-free `alloca`
   semantics). An object with explicit ranges is accessed only through range
   values; the `alloca` pointer is address-only.
7. The machine chooses one **placement** per function activation, subject to:
   (M1) objects whose byte-overlapping ranges can be simultaneously live on some
   path get disjoint extents; (M2) objects in different groups (or `distinct`)
   get disjoint extents; (M3) frames of different activations are disjoint;
   (M4) alignment. The placement is fixed for the activation.
8. **Address semantics**: `icmp` compares the placement's addresses;
   `ptrtoint`/`ptrtoaddr` return them; integer arithmetic and byte copies see
   the same numbers, so all observation channels agree by construction.
9. **Folds** may replace an equality comparison with `false` iff the two
   operands are (a) the same value / same constant offset (pure SSA
   arithmetic), (b) objects in different (non-⊥) groups, (c) an object versus a
   `distinct` object, or (d) an object versus another storage class (global,
   live heap allocation, dynamic alloca, `byval`/`dereferenceable` argument
   storage). Different constant offsets within one object are also unequal, but
   that fold is deferred to late passes because an independent object split
   would invalidate it (2.6.4). Everything else is left to the machine.
10. **`frame-commit`** is the only place where the partition is chosen. By
    default it colours the **fold-relevant** conflicts (a pair that `MayCollide`
    *and* that a live comparison compares): those pairs end up in different
    groups; conflicting pairs no comparison uses, and objects that conflict with
    nobody, stay **uncommitted** (wildcard, protected by M1 while the overlap
    lasts, reclaimable afterwards). It may split groups and assign groups to new
    objects, but never merge two existing groups.
11. **Reuse** is the layout problem `given (M1, M2, sizes, alignments)`: a
    deterministic packing pass places every object in the static frame. There is
    no shrinking, no use-interval heuristic, no marker matching, and
    `StackColoring` is deleted.
12. **Refinement discipline**: extending a range is always sound; shrinking a
    range requires that the removed part has no accesses and that every
    separation it implied for surviving observations is preserved (normally
    already materialized in the groups); splitting an object into independently
    placed objects requires the object's address to be unobserved; merges of
    identical objects likewise.

## 2. Why this model

The proposal phase produced five complete candidate designs with deliberately
different cores:

| Candidate | Core | Main issue |
| --- | --- | --- |
| D1 | explicit slots + fresh range values, `distinct` tags added by folds | fold-created state; constraint-monotonicity is a pass obligation (the `#131927` class) |
| D2 | one allocation per live range (`stack.free`), `distinct` pin added by folds | address stability across a local's ranges is lost; fold-created pin; interference definition had a defect |
| D3 | repair `alloca`+`lifetime` in place, prescriptive regions, `distinct` tag | keeps one SSA value spanning several live ranges (violates the project's "one live range per value" premise) |
| D4 | committed physical placement (cells, offsets) as IR facts | commits more than needed (offsets/order), "placement never changes" and "same-placement replacement" disciplines |
| **D5/AGS** | **commit only the one-way separation relation (groups); ranges as access values; folds read only the committed relation** | larger IR change (ranges are the access handles); the commit's policy is where the optimization/stack trade-off lives |

AGS was selected because it is the only direction in which **no optimization
creates state**: a fold reads the committed partition and writes a constant;
the partition can only be refined. Every other candidate needs a pass obligation
whose violation silently reintroduces the class of bugs the model exists to
remove ("fold must add a tag", "the tag must not be dropped", "the constraint
must be materialized before deleting the witness", "the placement must never
move"). AGS has no such obligation for folds; its remaining pass obligations
(shrink conservation, split eligibility, inliner cross-frame rule) are
*pessimization-only* obligations: violating them costs stack, not soundness, and
each has a debug checker.

AGS also keeps the optimization budget: the measured C++ self-assignment fold
(`05` §5.2.1) is recovered *by construction* (two objects that may be live
together are separated by the commit, so the comparison folds, and the layout
really does separate them); the dead-store, promotion, inlining, coroutine and
sanitizer interfaces become *more* precise than today's marker matching; and it
deliberately drops only the unguessable-alloca fold family (`#34450`,
rust#130388), which the dossier shows to be unsound as implemented and
accidentally non-reproducing today.

## 3. Requirements compliance (summary)

| Requirement (AGENTS.md, `04` R1–R10, C1–C15) | How AGS satisfies it |
| --- | --- |
| R1 computable from IR, verifier-enforced | ranges are operand-defined (`frame.end(%r)`); object/group/range shapes and range re-entry are verifier rules (§03) |
| R2 non-overlapping ranges may share | same group / uncommitted + placement freedom; `MayCollide` decides what *must* be separate |
| R3 overlapping ranges must not share | placement rule (M1), enforced by the layout and re-checked by a layout certificate |
| R4 static frame | all objects are entry-block declarations; placement is a fixed frame |
| R5 inlining does not blow up the stack | inliner remaps callee objects into caller groups (injective on callee groups; cross-frame rule); no marker synthesis; no degenerate-slot regime |
| R6 address semantics consistent | one placement per execution; folds read only committed separation; `icmp`/`ptrtoint`/integers/bytes all read the placement |
| R7 reliable reuse | frame size = f(committed partition, ranges); deterministic layout; no best-effort shrinking |
| R8 EH | ranges end on cleanup paths; missing ends only widen (sound); unwinding pops activations |
| R9 compatibility | legacy mode keeps today's IR semantics; `frame-upgrade` converts markers; new intrinsics have new names; no ABI change |
| R10 operational semantics | §02 is a stepwise abstract machine; §07 gives the `llubi` extension plan |
| C15 one live range per value | `frame.range` yields a fresh value/provenance per activation; no alloca is the identity of several ranges |
| C6 no zapping | address computation on dead values stays defined; only access is gated by liveness/provenance |
| C8 dynamic allocas | out of the model, unchanged; never grouped, never folded |
| C9 coroutines/setjmp | ranges spanning a suspend keep value/address; `returns_twice` is conservative |
| C10 sanitizers | range regions are the poison/unpoison brackets; provenance-based staleness |
| C12 new allocation forms | `structured.alloca`/`parallel_alloca` are objects with groups; interaction specified |
| C14 stack ≡ heap | groups are the stack instance of the Allocator Provenance Model's `alloc_disjoint`; the top-level frame-disjointness axiom is shared |

## 4. Measured evidence used in this proposal

Verified first-hand in this checkout (`build/bin/{clang,opt,llc,lli}`; commands
in the running text of the documents below):

- `opt -passes=instsimplify` still folds `icmp eq` of two disjoint-lifetime
  allocas to `false` (the `#45725`/`#43687` shape), and `f(true); f(false)` is
  still produced for the `#45725` function.
- `lli` on the `#132085` two-1000-byte-alloca program exits `1` with
  `--stackcoloring-lifetime-start-on-first-use=1` and `0` with `=0`: the backend
  really does merge declared-overlapping ranges by default.
- The `05` §5.1.1 `foo` example (`z/x/y`) compiles with `clang -O2` to an
  **8200-byte** frame both with the default pipeline and with
  `-stackcoloring-lifetime-start-on-first-use=0`; `-print-after=stack-coloring`
  shows one 4096-byte slot dead. This matters for the cost discussion: the
  first-use shrink is *not* currently buying the 12 KiB→4 KiB compression the
  pass's comment describes.
- The inlined C++ self-assignment shape (a reduced `Str::operator=`) has the two
  objects' ranges completely overlapping and the comparison eliminated at `-O2`
  — the fold AGS must preserve.
- `captures(address)` and `ptrtoaddr` exist in this checkout
  (`llvm/docs/LangRef.md` §Pointer Capture; `attributes` `captures`), which is
  the analysis surface AGS uses for "address-observed".

## 5. Document map

| File | Contents |
| --- | --- |
| `01-model-overview.md` | The entities, IR syntax, examples, design decisions, relation to prior proposals. |
| `02-operational-semantics.md` | The stepwise abstract machine, placement validity, UB/poison, transformation contract, `frame-commit`. |
| `03-verifier-and-well-formedness.md` | Verifier rules V1–V6, layout certificate, pass obligations and why they are sound. |
| `04-addresses-identity-and-folds.md` | Address algebra, the fold matrix, stability lemmas, consistency, the `03` catalogue class by class. |
| `05-reuse-and-frame-layout.md` | `MayCollide`, the commit policy, the layout algorithm, inlining, sub-extents/SROA, measured cost. |
| `06-optimizations-and-frontends.md` | `05` section by section; AA/DSE/promotion/GVN/coroutines/sanitizers; frontends and new allocation forms. |
| `07-upgrade-and-validation.md` | Legacy mode, `frame-upgrade`, deprecation, `llubi` extension, tests and measurements. |
| `08-risks-and-open-problems.md` | Objections and rebuttals, open problems, comparison with the four other candidates. |
