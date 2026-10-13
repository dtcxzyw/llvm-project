# Proposal: Scoped Locals (SL)

*Complete replacement of `alloca` + `llvm.lifetime.start/end` for statically
allocated stack variables. LLVM 24.0.0git (October 2026 checkout). The problem
dossier is `research/problem/`; this document set is the normative design.*

## 0. One paragraph

A stack local is a **scope value**: `%p = frame.local T, align A` opens a live
range and returns the handle; `frame.end %p` closes it. The *site* (the
instruction) is the storage identity — one frame slot per activation, so every
dynamic instance of a site has the same address — while each execution gets a
fresh instance token. There is no `alloca`, no separate object value, no
`lifetime` marker, and no constraint instruction. All static relations the
compiler uses are **exact**: `Overlap(a,b)` ("some execution has both live")
is decided by one 3-state reachability per site; `LiveAt(s,p)` uses the same
automaton. No relation is approximated: there is no conservative
over-separation, no under-sharing, and no fold-created state. A comparison of
two distinct roots folds to `false` **iff `Overlap` holds** (and the pointers
are in bounds); the same-root case is address arithmetic. Reuse is the layout:
roots that cannot overlap share bytes, and the opener resets its bytes, which
is what makes sharing value-safe.

## 1. Frontend needs (unchanged list, new mechanisms)

| Frontend need | SL mechanism |
| --- | --- |
| reuse across declared scopes | layout merges `Overlap`-free sites; `frame.local` sites are the units |
| fold `&a == &b` for overlapping lifetimes | `Overlap(a,b)` exact → `false`, no state written |
| coherent pointer semantics | one placement per activation; every channel reads it |
| freshness / invalidation per scope | fresh instance token per opener execution; `frame.end` kills the token; `renew` starts a new one in the same storage |
| stable addresses inside a scope | the site's slot is fixed for the activation; all instances share it |
| freedom when the address is never observed | unobserved sites can be split, merged, promoted; the layout merges freely |
| no surprises | ranges only extend (shrink only for address-unobserved sites); folds are exact facts of the IR |
| minimal annotation burden | one instruction per scope; `renew` only for placement-new/union-style nesting; frontends can emit no scopes and let the upgrade materialize them |

## 2. The model in twelve lines

1. **Site** — one `frame.local` instruction: storage identity, per activation
   one frame slot. No object value.
2. **Handle** — the SSA value the instruction returns; the only way to access
   the storage; carries a fresh instance token, an activation, and a constant
   offset.
3. **Instance** — one dynamic execution of the site; token live from the
   opener until an `frame.end` (or function exit, which widens).
4. Address = `Π(root).lo + offset`; instances of a site share the address.
5. **`renew`** — `frame.local T, renew(%q)`: a new lifetime at `%q`'s address
   inside `%q`'s storage (placement new, union member, refresh); fresh token;
   starts nested in `%q`'s scope; resets its bytes.
6. **`distinct`** — monotone site attribute: never co-located with anything.
7. **Exact relations** — `Overlap(a,b)`: some execution has instances of
   `a`,`b` live simultaneously; `LiveAt(s,p)`: every execution reaching `p`
   has `s` live. Both are decided by one 3-state reachability per site
   (`O(n·(V+E))` per function, `O(1)` queries). No approximate may-facts
   anywhere; `Overlap` itself is the exact existential relation.
8. **Placement** — one `Π` per activation: `Overlap` pairs disjoint (M1),
   `distinct` disjoint from everything (M2), frames/heap/globals disjoint (M3),
   alignment (M4). `renew` addresses are pinned to their operand.
9. **Fold** — resolve both pointers to `(root, constant offset)`: same root →
   compare offsets; different roots → `false` iff `Overlap`; nothing else
   folds. Folds create no instructions.
10. **Stability without witnesses** — shrink is allowed only for
    address-unobserved sites; a surviving observer of a pair keeps both sites
    observed, so the relation a fold used cannot disappear while it is
    observable; if no observer survives, the folded value is unobservable.
11. **Inlining** — clone sites; for every address-observed caller site used in
    the inlined body, extend its scope over the inlined region (a sound
    extension), which makes it `Overlap` every cloned callee site and therefore
    preserves the source's cross-frame inequalities structurally. No
    constraints, no per-pair enumeration.
12. **Upgrade** — `alloca` + markers become sites/ends (marker-free allocas
    become an explicit entry site with no end); nothing is implicit.

## 3. Requirements compliance

| Requirement (`research/problem/04` R1–R10, C1–C15) | How SL satisfies it |
| --- | --- |
| R1 lifetimes computable/verifiable from IR, no use-walking | scopes are operand-defined instructions; `Overlap`/`LiveAt` are reachability queries on the CFG |
| R2 non-overlapping may share | layout co-locates `¬Overlap` pairs whenever its packing can; the opener resets make sharing value-safe |
| R3 overlapping must not share | M1 with the **exact** `Overlap`; certificate re-checks |
| R4 static frame | sites are frame slots; layout allocates them at codegen |
| R5 inlining does not bloat the stack | scopes clone locally; cross-frame facts are preserved by one scope extension per observed caller site |
| R6 address semantics consistent, fold iff overlapping | one `Π`; folds are `Overlap`/same-root arithmetic |
| R7 reliable reuse | the merge condition is exactly `¬Overlap`, recomputed on the final IR, deterministic |
| R8 EH | ends on cleanup paths; missing ends widen |
| R9 compatibility | upgrade path for all existing IR (`06`); frontends may migrate one storage at a time (V6) |
| R10 operational semantics | `02` is the stepwise abstract machine; `06` gives the llubi plan |
| C15 live ranges are values | statically distinct ranges are distinct sites (fresh SSA values); a loop site is one declared range with a fresh token per instance (`01` §1.2) |
| C1 no future peeking | folds read the current CFG's exact relations only |
| C2 all observations consistent | one `Π` per activation |
| C3 prescriptive lifetimes | scopes are the prescription; shrink needs the no-access proof and an unobserved site |
| C5 coalescing escaped objects | `¬Overlap` sites share regardless of escape |
| C6 no zapping | address computation is defined on dead handles |
| C8 dynamic allocas | out of the model, shared semantics (`02` §2.2 R-DYNALLOCA) |
| C9 coroutines/setjmp | scopes are rebuilt per split function; `returns_twice` uses synthetic edges and merges nothing |
| C10 sanitizers | scopes are the poison/unpoison brackets; per-byte shadow over co-located scopes is conservative (best-effort parity with today's marker-based instrumentation) |

## 4. What this design deletes

| Earlier machinery | Why it is gone |
| --- | --- |
| `alloca` as the local's carrier | replaced by `frame.local`; the site is the storage identity |
| `llvm.lifetime` | replaced by `frame.end`; missing ends widen |
| the object/range split | the handle is the range; address-only uses stay on the handle |
| `frame.separate` / fold-created tags | folds are exact facts; no state is written |
| may-live analysis (`MayOverlap`) | exact `Overlap`, decided by one 3-state reachability per site; no approximate may-facts |
| implicit whole-function lifetimes | every site has an explicit scope; marker-free IR upgrades to an explicit entry scope |
| fold-relevance gates, commit passes, partitions | nothing to commit: the layout reads exact relations |
| sub-extents | atomic sites; `renew` covers same-address nesting |

## 5. Decisions on the questions this design has been interrogated with

1. **`Overlap` is exact, not may.** A pair is separated iff some execution has
   both live; a comparison folds iff that is true (and the pointers are in
   bounds). There is no over-approximation, so no provable sharing is lost;
   the relation is computed by one 3-state reachability per site
   (`O(n·(V+E))` per function, `O(1)` per query). Out-of-bounds derived
   pointers are not protected by M1 and never fold.
2. **No implicit lifetimes.** An object with no scope does not exist; the
   upgrade gives marker-free entry allocas an explicit entry `frame.local` with
   no end. A multi-period observed alloca becomes one whole-function root plus
   one `renew` per period (the LangRef "second start does not change the
   address" guarantee).
3. **No `alloca`.** The storage identity is the site; same-storage nesting is
   `renew`; dead addresses live on the handle; refresh is a new site or a
   `renew`. A renewal never outlives its parent (V4 requires all ancestors live
   at every use; R-END ends descendants), so a root family is live only inside
   its root and root-level sharing stays value-safe.
4. **`frame.end` is not a memory barrier.** Bytes persist; a later opener of a
   co-located site resets them; a load through a dead token is poison.
5. **Folds are pure.** No instruction is created; read-only analyses may fold;
   `distinct` is a fold fact too (against sites and live foreign storage).
6. **Cross-frame facts are structural.** The inliner uses the reachability
   closure: if the callee observes any non-callee pointer, every
   address-observed caller site is extended over the inlined region; no
   constraints, no per-pair enumeration.
7. **Dynamic allocas, VLAs, `stacksave`/`stackrestore` are out of the model**
   and keep the shared semantics; a dynamic alloca is promoted to a site only
   when per-instance address identity is unobservable.
8. **`distinct` is the only extra-strength declaration** (GC roots, absolute
   allocation identity); everything else is derived from scopes.

## 6. Document map

| File | Contents |
| --- | --- |
| `01-model.md` | Entities, IR, exact relations, placement, examples, boundaries. |
| `02-operational-semantics.md` | The stepwise machine, UB/poison, transformation contract, stability lemmas. |
| `03-verifier-and-layout.md` | Verifier rules, structure checks, layout and certificate, checkers. |
| `04-addresses-and-folds.md` | Address algebra, fold matrix, stability, catalogue class by class. |
| `05-optimizations-and-frontends.md` | AA/DSE/GVN/MSSA, pass ports, inliner details, frontends. |
| `06-upgrade-and-validation.md` | `frame-upgrade`, deprecation, llubi, tests, measurements. |
