# 03 — Verifier, Structure Checks, and Layout

## 3.1 Verifier rules

### V1 — sites

- `frame.local T, align A`: `T` has a constant non-zero size (zero-size sites
  are rejected; they have no observable semantics), `A` a power of two.
- A root site is an ordinary instruction anywhere in the function; the frame
  slot it denotes is allocated once per activation by the layout.
- `distinct` appears only on a root site with non-zero size; it is monotone
  (passes may add, never clear).
- All sites of a function live in one address space; `addrspacecast` produces
  foreign pointers, not sites.
- Dynamic allocas (non-constant size, `stacksave` region) are not sites and
  carry no scopes or `distinct`.

*Cost*: O(1) each.

### V2 — ends

- `frame.end %p`: `%p` is directly the result of a `frame.local`, or `poison`.
  No `phi`, `select`, `bitcast`, GEP or `freeze`; a pass that cannot keep the
  shape clones or drops the scope instead of re-pointing it.
- Several ends per site are allowed (one per exit path). Missing ends widen
  the instance to function exit (sound).

*Cost*: O(1) each.

### V3 — one live instance per site (re-entry)

Using the 1-site product automaton of `01` §1.4:

- the opener of a site is not reachable while the site is live
  (`Reentry(s) = false`);
- consequently at most one instance of a site is live at any time.

*Repair*: insert missing ends on paths that re-enter (or widen the scope to a
region that cannot be re-entered). The verifier never rewrites IR itself.

*Cost*: O(V+E) per site, O((V+E)·sites) per function; with the may-bitset
prefilter, near-linear in practice.

### V4 — renewal

- `renew(%q)`: `%q` is a handle of this function or a constant GEP of one that
  resolves locally (same shape rule as `02` §1.4); foreign or non-constant
  operands are rejected.
- `LiveAt(parent_site, renew_opener)` must hold (exact query): the parent
  instance is definitely live when the renewal opens.
- The renewed extent `[off, off+size)` lies inside the parent scope's extent.
- A `renew` site is nested in its parent scope: its opener is dominated by the
  parent's opener, and no parent end dominates any of its uses.

*Cost*: O(V+E) per renew; the shape check is local.

### V5 — `distinct` and placement certificate (V7 below)

- A `distinct` site is disjoint from every other site in every placement; the
  layout certificate checks it.

### V6 — no mixed modes

A module is either legacy (`llvm.lifetime`, converted by `frame-upgrade` before
the first middle-end pass) or converted. A `frame.local` whose storage still
has `llvm.lifetime` markers is a verifier error. Legacy IR that is never
upgraded keeps the old semantics (and its known inconsistencies): compatibility
window only.

### V7 — layout certificate (on demand, `-verify-frame-layout`)

Recompute from the **final IR**, per function:

1. every pair of root sites whose extents share bytes satisfies
   `¬Overlap(a,b)` (exact query), and neither is `distinct` against the other;
2. every `distinct` site is disjoint from all other sites and from foreign
   classes;
3. alignment (M4), `renew` containment, and the frame size report.

M3 (frames vs heap/globals/other activations) is a frame-allocation property,
checked by the frame allocator, not by this certificate.

*Cost*: O(shared pairs · (V+E)) worst case, with the may-bitset prefilter for
negative answers.

### 3.1.1 What is deliberately not a verifier rule

- Liveness of every access (would need alias analysis): dead-token accesses are
  **dynamic** poison/UB, exactly as marker semantics is today.
- That a scope covers all of a source variable's uses: that is the frontend's
  obligation (`05` §5.5); the verifier checks only shapes and relations.
- The fold rule: folds are exact facts; a pass that folds without `Overlap` is
  a normal optimization bug, not verifier-detectable (operands are erased).
  The instrumented `-verify-frame-folds` (debug) records folded pairs and
  re-checks `Overlap`/same-root arithmetic for tests and CI.

## 3.2 Structure checks and their cost

| Check | Cost |
| --- | --- |
| V1/V2/V5/V6 shapes | O(1) per instruction |
| V3 re-entry | 1-site product, O(V+E) per site; bitset prefilter |
| V4 renewal | O(V+E) per renew + local GEP resolution |
| `Overlap(a,b)` | 2-site product, O(V+E) per queried pair, cached per function |
| `LiveAt(s,p)` | 1-site product, cacheable as `live` state sets per point |
| V7 certificate | O(shared pairs · (V+E)) |
| layout | greedy packing with `Overlap` queries on candidates |

The may-live bitset (one forward dataflow, O((V+E)·sites/64)) is used only as a
**negative prefilter**: if the bits of two sites never meet, `Overlap` is
false. Positive candidates run the exact product. No may fact is ever used as
a fact.

## 3.3 Layout

Given the final function:

1. units are **root sites**; `renew` sites are pinned to their operand's
   address and participate through their root;
2. order roots deterministically: size descending, definition order as tie
   break;
3. place each root at the lowest aligned offset whose extent does not overlap
   any already-placed root that must be separated from it:
   - `Overlap(a,b)` or `distinct` on either → must be disjoint;
   - otherwise the two may share, and the packing prefers the lowest offset
     where they fit (greedy first-fit), so **every** `¬Overlap` pair that can
     share is given the chance;
4. emit frame indices; no IR rewriting, no RAUW, no post-isel edits.

Properties:

- **Cannot fail**: a fresh extent is always available.
- **Deterministic**: same IR → same layout (reproducibility; every valid
  placement is a machine behavior, so the choice itself is free).
- **Exact reuse**: the separation relation is `Overlap ∪ distinct`, not an
  approximation; nothing provably shareable is separated by the relation
  itself (packing heuristics may still leave bytes unused — that is a quality
  knob the certificate does not constrain).
- **No shrinking**: the layout never narrows a scope; declared lifetimes are
  respected. This deletes the first-use merge that caused `#132085`.
- `distinct` sites never share; zero-size sites do not exist (V1).

### 3.3.1 Inlining edits produced by the layout step

The inliner (`02` §2.4.5) needs to widen observed caller scopes over the
inlined region. Implementation:

1. collect the set of caller handles used in the callee body in an
   address-observing position (comparison, `ptrtoint`/`ptrtoaddr`, capture,
   store, return);
2. for each such caller **site**, delete the ends that could execute before the
   inlined region is finished on some path (deleting an end is an extension),
   or move the opener earlier if the opener does not dominate the inlined
   region; the result contains the whole inlined region;
3. if a site's ends are inside a loop such that extension would keep it live
   unboundedly, fall back to `distinct` on the cloned callee sites that are
   compared/captured (coarser, always sound).

## 3.4 Debug and CI checkers

| Checker | What it does |
| --- | --- |
| `-verify-frame-layout` | V7 certificate |
| `-verify-frame-folds` | instruments the fold path: records `(root1, root2)` (or same-root offset pair) before each fold and re-checks the exact relation at the end of the pass. Pure debug aid, no state in the IR |
| `-verify-frame-shrink` | instruments scope shrinking: snapshots surviving observations before the edit and re-checks 2.4.3 |
| `-verify-frame-inline` | records caller handles observed in the callee and checks each site's extension or `distinct` fallback |

There is no access-handle checker: with no object value there is no second way
to address a local.

## 3.5 Producibility

| Rule | Fallback |
| --- | --- |
| V1 sites | keep the local in the shared model (dynamic alloca-like); without a scope it is never merged |
| V2 ends | delete the scope (widen to function exit) |
| V3 re-entry | insert the missing ends or widen |
| V4 renewal | use a new `frame.local` site instead of a renewal (address may differ) or widen the parent |
| V7 layout | a fresh extent is always legal; the layout never fails |

Frontends that cannot compute precise scopes emit the whole-function scope
(explicit `frame.local` at entry with no end): correct, never merged, never
folded.
