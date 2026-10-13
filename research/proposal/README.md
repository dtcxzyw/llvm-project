# Proposal: Explicit Separation Constraints (ESC)

*Complete design document for the replacement of `alloca` + `llvm.lifetime`
in LLVM. Status: second-generation model after the first candidate (AGS:
groups + `frame-commit`) was rejected as too much machinery. LLVM 24.0.0git
(October 2026 checkout). The problem dossier is `research/problem/`.*

## 0. Start from the frontend

A frontend needs the eight things below from the stack model. Everything in ESC
is derived from this list; anything not on it was deleted.

| Frontend need | What it looks like in practice | ESC mechanism |
| --- | --- | --- |
| **1. Reuse across declared scopes** | clang block scopes, C++ full-expressions, Rust `StorageLive/Dead`, Julia GC liveness; stack size after inlining | the layout merges objects whose declared ranges can never be simultaneously live |
| **2. Fold `&a == &b` for overlapping lifetimes** | C++ self-assignment (`&s == this`), `SmallVector`-style checks, pointer keys | ranges are declared facts; a comparison of two objects whose ranges may overlap folds to `false` and **records the commitment as an explicit constraint** |
| **3. Coherent pointer semantics for dead pointers** | Rust safe code compares dangling pointers; C `uintptr_t` arithmetic | one placement per activation; every channel (`icmp`, `ptrtoint`, integers, bytes) reads it |
| **4. Freshness / invalidation per scope** | Rust `StorageDead`, ASan use-after-scope, use-after-move | each range is a fresh SSA value; access through a stale one is poison/UB |
| **5. Stable addresses inside a scope** | coroutines, GC frames, `withUnsafePointer`, leaked pointers | an object's address is fixed for the activation; a range does not move it |
| **6. Freedom when the address is never observed** | mem2reg/SROA on ordinary locals; no guarantees needed | no observation → nothing to preserve; splits, merges, promotion, narrowing are free |
| **7. No surprises** | "don't shrink my scopes" (`#132085`), same result at `-O2` with/without `black_box` | ranges may only be *extended* by transformations; folds are stable because commitments are explicit instructions |
| **8. Minimal annotation burden** | frontends already emit scopes; they will not manage proofs | ESC has exactly one new instruction, and the compiler emits it itself; a frontend that emits no ranges keeps the semantics (objects stay whole-function live), paying stack size unless `frame-upgrade` can synthesize use-region ranges for its address-unobserved objects (`07` §7.2 step 8) |

Two principles follow, and they are the whole design:

- **The frontend's scope declarations are the semantic facts.** An object is
  live exactly where its declared ranges say; overlapping declared ranges must
  be at different addresses; non-overlapping ones may share. No use-analysis is
  ever consulted for address identity (`04` C1).
- **A fold that needs a commitment writes it down.** When a comparison folds
  using "these two may be live together", the fold inserts
  `llvm.frame.separate(a, b)` — an explicit, permanent, pairwise constraint.
  That is the *only* piece of state a fold can create, it is visible in the IR,
  and it is exactly as big as the optimization that consumed it.

## 1. The model in outline

1. **Object** — `alloca` (entry block, constant size) with an optional monotone
   `distinct` flag. Owns the storage and the address identity. No group operand.
2. **Range** — `%r = llvm.frame.range(%obj)` … `llvm.frame.end(%r)`: a fresh SSA
   value with fresh provenance per activation, the access handle, declared by
   the frontend. Whole-object only.
3. An object with **no** range has an implicit whole-function range: its own
   pointer is the access handle (today's marker-free `alloca`).
4. **Constraint** — `call void @llvm.frame.separate(ptr %a, ptr %b)`: a
   side-effecting, permanent, function-local **entry-block declaration** of
   `addr(a) ≠ addr(b)`, read by R-ENTRY (`02` §2.2.3). The only commitment a
   fold creates.
5. **`distinct`** — a monotone per-object flag for frontends that need absolute
   uniqueness (e.g. GC roots): never co-located with anything.
6. **Placement** — one choice `Π` per activation, satisfying: M1 (objects whose
   ranges may be simultaneously live have disjoint extents), M2 (every
   `frame.separate` pair is disjoint), M3 (frames/heap/globals disjoint), M4
   (alignment). Fixed for the activation; every observation reads it.
7. **Folds** replace an equality comparison with a constant iff: an existing
   `frame.separate` constraint or `distinct` covers the pair; or the pair may
   overlap (`MayOverlap`) — in which case the mutating fold **inserts the
   constraint**; or the pair is against a permanent storage class; or it is
   same-value arithmetic. Same-object constant offsets write an offset
   observation. Nothing else folds.
8. **Stability is trivial**: constraints are permanent instructions; later
   canonicalization, range shrinking, dead-code deletion, or inlining cannot
   remove them. Shrinking a range of an *address-observed* object is not
   allowed at all (`02` §2.6.3); unobserved objects shrink under the
   no-access proof.
9. **Reuse** is the layout: merge objects whose ranges cannot be simultaneously
   live, subject to M1/M2. Deterministic, recomputed from the final IR.
10. **Shrinking** needs the no-access proof (for accesses) and is allowed only
    for address-unobserved objects (`02` §2.6.3); folds are protected by their
    own constraints (need 7), and *unfolded* observations are exactly what the
    second condition protects.
11. **No `frame-commit`, no group partition, no uncommitted state, no
    fold-relevance gate, no colouring policy pass.** The frontend declares
    scopes; folding passes declare commitments; the layout decides reuse.
12. **Inlining** clones objects, ranges and constraints, and inserts constraints
    for cross-frame comparisons that would otherwise become co-locatable.
13. **Resolution** — which object a pointer derives from is decided by one
    syntactic helper (`02` §2.2.4: casts, constant GEPs/`ptradd`, `phi`/
    `select`); unresolvable operands never fold, constraint operands must
    resolve uniquely, and `phi`/`select` arms fold only if all agree.
14. **Memory effects are fixed** (`06` §6.3.1): `frame.range`/`frame.end` are
    argument-memory clobbers of the object, `frame.separate` is an
    `assume`-shaped no-effect call that DCE keeps; the limited set of analyses
    that need object-extent precision is enumerated with its ports. The upgrade
    runs automatically (`07` §7.1); legacy mode keeps today's semantics and is
    a compatibility window only.

## 2. Why this is the frontend-facing minimum

The previous candidate (AGS) encoded "these two must differ" as a global
*partition* computed by a `frame-commit` pass, and paid for it with a chain of
policies: when to commit, which conflicts to materialize, how to colour, when to
re-run, what to do with never-merged groups. From the frontend's point of view,
that machinery serves no language rule: the only thing a frontend ever needs is
"reuse where scopes do not overlap" and "unequal where they do". ESC states both
directly:

- **Reuse** needs no committed policy; it is the layout on the final ranges.
- **Inequality** needs one fact per folded comparison; the fold writes it.

Everything the previous model computed, ESC derives or writes locally:

| AGS machinery | ESC |
| --- | --- |
| `frame.group` tokens + partition | deleted |
| `frame-commit` pass, fold-relevance gate, colouring, re-runs | deleted |
| uncommitted/⊥ wildcard state | deleted (no constraint = may share) |
| "never merge groups" pass obligation + checkers | deleted (constraints are per pair) |
| non-transitive-sharing puzzles, join-vs-fresh choices | deleted |
| fold-created *tags* that other passes must preserve | one explicit instruction, never removed by construction |
| residual "materialized but unused" waste | none beyond "the folded value died and its constraint stayed" — one slot, accepted by decision (`08` §8.2) |

## 3. Requirements compliance

| Requirement (AGENTS.md, `research/problem/04` R1–R10, C1–C15) | How ESC satisfies it |
| --- | --- |
| R1 lifetimes computable from IR, verifier-enforced | ranges are operand-defined (`frame.end(%r)`), constraints have a local operand shape; no use-walking for lifetimes |
| R2 non-overlapping may share | the layout merges them |
| R3 overlapping must not share | M1; the layout separates them; a certificate re-checks |
| R4 static frame | entry-block objects, fixed placement |
| R5 inlining does not bloat the stack | inliner emits ranges for clones; layout merges across call sites; no marker synthesis |
| R6 address semantics consistent, `icmp` folds exactly when ranges overlap | fold rule need 7; one placement per activation |
| R7 reliable reuse | the merge condition is `¬MayOverlap` over declared ranges, recomputed deterministically; no best-effort shrinking |
| R8 EH | ends on cleanup paths; missing ends widen |
| R9 compatibility | ranges replace markers 1:1; `frame.separate` is new; legacy IR keeps working through `frame-upgrade` (`07`) |
| R10 operational semantics | `02` is a stepwise abstract machine; `07` gives the `llubi` plan |
| C15 one live range per value | `frame.range` returns a fresh value per activation; implicit range for range-free objects |
| C1 no future peeking | folds read declared ranges and existing constraints only |
| C2 all observations consistent | one `Π`; constraints force separation |
| C3 prescriptive lifetimes | ranges are the prescription; shrinking needs the no-access proof and the observation condition (`02` §2.6.3) |
| C5 coalescing escaped objects is a feature | escaped objects with non-overlapping ranges share freely; comparisons stay coherent |
| C6 no zapping | address computation stays defined |
| C8 dynamic allocas | unchanged, never folded |
| C9 coroutines / setjmp | ranges span suspends; `returns_twice` conservative |
| C10 sanitizers | ranges are the poison/unpoison brackets |

## 4. What the frontend sees, before and after

Today:

```llvm
%x = alloca i32
call void @llvm.lifetime.start.p0(ptr %x)
store i32 1, ptr %x
call void @use(ptr %x)
call void @llvm.lifetime.end.p0(ptr %x)
```

ESC:

```llvm
%x = alloca i32                       ; object (address identity, storage)
%r = call ptr @llvm.frame.range(ptr %x)   ; the live range: fresh value per activation
store i32 1, ptr %r
call void @use(ptr %r)
call void @llvm.frame.end(ptr %r)
```

The **migration cost** is real: every access inside a declared range must go
through the range value, which for a frontend is an addressing-layer change
(§`06` §6.4), not a local pointer swap. The mitigations are: objects with no
explicit range keep the implicit whole-function range and need no change (so
`-O0` and marker-free IR are unaffected); a frontend can migrate one variable at
a time; and the upgrade pass rewrites accesses with an implicit-range fallback
when provenance cannot be preserved.

When a comparison of two overlapping objects is folded, the compiler adds:

```llvm
call void @llvm.frame.separate(ptr %a, ptr %b)   ; permanent: these never share
```

The frontend never has to emit or maintain it (though it may, for guarantees the
compiler cannot infer).

## 5. Measured evidence used in this proposal

Verified first-hand in this checkout (`build/bin/{clang,opt,llc,lli}`):

- `opt -passes=instsimplify` still folds `icmp eq` of disjoint-lifetime allocas
  and still produces `f(true); f(false)` for the `#45725` function.
- `lli` on the `#132085` program exits `1` with first-use coloring on and `0`
  with it off: the backend merges declared-overlapping ranges by default.
- The `research/problem/05` §5.1.1 `foo` example compiles to **8200 bytes** with the default
  pipeline *and* with `-stackcoloring-lifetime-start-on-first-use=0`; the
  12 KiB→4 KiB compression attributed to first-use does not actually happen.
- The inlined C++ self-assignment shape has fully overlapping ranges and the
  comparison eliminated at `-O2`.
- `captures(address)` and `ptrtoaddr` exist in this checkout, the analysis
  surface used for the optional precision knobs.
- **Frame corpus** (646 functions, 14 clang `-O2` modules, this checkout):
  ESC as written gives **+0.54 %** object-frame bytes vs today's
  `StackColoring`; with the `frame-upgrade` use-region synthesis for
  marker-free unobserved objects it gives **−2.7 %** (`05` §5.7).
- **The `frame.*` consumer surface** was audited exhaustively: 168 lifetime
  special-cases in 68 files, with the attribute set and the port list fixed in
  `06` §6.3.1 (full table: `work/review/frame-memory-effects.md`).

## 6. Document map

| File | Contents |
| --- | --- |
| `01-model-overview.md` | Entities, IR, examples, decisions, relation to prior proposals. |
| `02-operational-semantics.md` | The stepwise machine, placement validity, UB/poison, transformation contract, constraint insertion. |
| `03-verifier-and-well-formedness.md` | Verifier rules, the layout certificate, pass obligations and why they are safe. |
| `04-addresses-identity-and-folds.md` | Address algebra, fold matrix, stability, consistency, the catalogue class by class. |
| `05-reuse-and-frame-layout.md` | `MayOverlap`, the layout, inlining, SROA/promotion, measured cost. |
| `06-optimizations-and-frontends.md` | `05` section by section; AA/DSE/promotion/GVN/coroutines/sanitizers; frontends. |
| `07-upgrade-and-validation.md` | Legacy mode, `frame-upgrade`, `llubi` extension, tests and measurements. |
| `08-risks-and-open-problems.md` | Objections, the decisions taken on every audit question, scope boundaries, comparison with the other candidate designs. |
