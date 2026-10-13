# 03 — Verifier, Structure Checks, and Layout

## 3.1 Verifier rules

### V1 — sites

- `frame.local T, align A, addrspace(N)`: `T` has a constant, fixed, non-zero
  size (scalable/variable-size types are rejected; zero-size sites are
  rejected: they have no observable semantics), `A` a power of two.
- A root site is an ordinary instruction anywhere in the function; the frame
  slot it denotes is allocated once per activation by the layout.
- `distinct` appears only on a root site with non-zero size; it is monotone
  (passes may add, never clear). Adding `distinct` is a commitment: the site
  stops sharing; passes add it only to preserve a guarantee (inlining fallback,
  storage-class change).
- Sites in different address spaces are placed independently; folds,
  `Overlap` and renewals only relate sites of one address space
  (`addrspacecast` produces foreign pointers).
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

Using the per-site 3-state reachability of `01` §1.4:

- the opener of a site is not reachable in state 1
  (`Reentry(s) = false`);
- consequently at most one instance of a site is live at any time.

*Repair*: insert missing ends on paths that re-enter, or extend the scope so
that it is entered once (hoist the opener above the loop and delete the
in-loop ends — an extension). The verifier never rewrites IR itself.

*Cost*: O(V+E) per site, O(n·(V+E)) per function; queries O(1) afterwards.

### V4 — renewal

- `renew(%q)`: `%q` is a handle of this function or a constant GEP of one that
  resolves locally (same shape rule as `01` §1.2); foreign or non-constant
  operands are rejected.
- For the renewal site `t`, **every use of `t`'s handle (access, address use,
  capture, store, return, `frame.end`) must have all ancestors of `t`
  definitely live**: `LiveAt(ancestor, use)` for every ancestor (exact query).
  The opener alone is not enough: this is what stops a renewal from outliving
  its parent.
- The renewed extent `[off, off+size)` lies inside the parent scope's extent.
- Two non-nested sites whose extents share a byte must not be simultaneously
  live (M1): sibling renewals at overlapping bytes must have disjoint live
  regions (union members), and a renewal may not be live outside its parent.

*Cost*: O(V+E) per renew per ancestor; the shape check is local.

### V5 — `distinct` and placement certificate (V7 below)

- A `distinct` site is disjoint from every other site in every placement; the
  layout certificate checks it.

### V6 — no mixed modes per storage

Mixed modes are allowed only on **different storages**: a legacy alloca with
`llvm.lifetime` markers and a `frame.local` site may coexist in one module, but
no storage may carry both. `frame-upgrade` converts the legacy storages (it is
idempotent and leaves sites untouched), so a frontend can migrate one variable
at a time; the automatic pipeline insertion means a module that still contains
markers is converted before the first middle-end pass unless
`-disable-frame-upgrade` is used, in which case the legacy part keeps today's
semantics (and today's known inconsistencies).

### V7 — layout certificate (on demand, `-verify-frame-layout`)

The layout pass emits, besides frame indices, the **site → extent assignment**
it decided (a side table for the certificate; the IR itself is not rewritten).
The certificate re-checks from the final IR plus that assignment:

1. every pair of sites whose assigned extents share a byte and are not
   ancestor/descendant satisfies `¬Overlap(a,b)` (exact query);
2. every `distinct` root is disjoint from all other sites and from every live
   foreign allocation;
3. alignment (M4), `renew` containment, and the frame-size report.

M3 (frames vs heap/globals/other activations) is a frame-allocation property,
checked by the frame allocator together with the assignment's stack discipline;
it is not recomputable from one function's IR and is deliberately outside the
certificate.

*Cost*: O(shared pairs) after the per-site reachability sets are computed,
each check being an O(1) bitset test. The sets are computed once per function
(the `Live`/state bitsets of `01` §1.4) and invalidated when the CFG or any
scope changes; no cache lives across passes.

### 3.1.1 The general verification algorithm

No structural assumption: arbitrary CFG, loops, conditional openers, any number
of ends per site, crossing regions. `n` = sites, `I` = instructions.

**Pass 1 — linear scan, O(I).** Collect sites, their ends, and renewals; all
shape/containment checks are local (resolve the operand chain, compare constant
offsets/sizes). Group the `LiveAt` queries: `queries[s]` = the renewal
positions whose ancestor chain contains `s`.

**Pass 2 — one 3-state traversal per site, O(V+E) each.**

```
for s in sites:
  worklist = [(entry, 0)];  seen[block][state] = false
  while worklist not empty:
    (B, st) = pop
    if seen[B][st]: continue
    seen[B][st] = true
    cur = st
    for i in B:                       # instructions in order
        record(i, s, cur)             # state of s while i executes
        if i = opener(s):
            if cur == 1: report REENTRY(s)   # V3
            cur = 1
        elif i in ends[s]:
            if cur == 1: cur = 2
    for B' in successors(B): push (B', cur)

  for (R, p) in queries[s]:           # V4
      let S = { recorded states of s at p }
      if S is empty: continue         # unreachable instruction, no execution
      if S != {1}: report NOT_LIVE(s, R)
```

Why it is exact: each site has one opener; no re-entry makes every instance a
single interval; the `(block, state)` traversal visits each pair once and
records the state of `s` at every instruction on every path, so `S = {1}` is
exactly "every execution of `p` has `s` live" (states 0 or 2 in `S` are the
witnesses that some path reaches `p` without `s` open).

**Pass 3 — interference tests (on demand: the V7 certificate and the
layout).** For two sites `a`,`b`:

```
Overlap(a,b) ⇔ opener(b) ∈ { i | record(i, a, 1) }
               ∨ opener(a) ∈ { i | record(i, b, 1) }
```

i.e. take the two traversals' state-1 marks and test one membership (O(1) with
a bitset of instruction ids). The certificate runs the test for every pair
whose assigned extents share bytes.

**Complexity.** O(I + n·(V+E) + Q) time with O(V) memory per traversal
(traversals are sequential and their marks are discarded after the queries),
where `Q` is the number of renewal queries; the certificate adds O(m) tests for
`m` sharing pairs. A batched implementation keeps a 3n-bit vector per block and
runs the same information as a worklist dataflow: O((V+E)·n/64) word
operations. There is no per-pair product, no fixpoint over pairs, no use
walking, and no structural precondition.

### 3.1.2 What is deliberately not a verifier rule

- Liveness of every access (would need alias analysis): dead-token accesses are
  **dynamic** poison/UB, exactly as marker semantics is today.
- That a scope covers all of a source variable's uses: that is the frontend's
  obligation (`05` §5.5); the verifier checks only shapes and relations.
- The fold rule: folds are exact facts; a pass that folds without `Overlap` is
  a normal optimization bug, not verifier-detectable (operands are erased).
  The instrumented `-verify-frame-folds` (debug) records folded pairs and
  re-checks `Overlap`/same-root arithmetic for tests and CI.

## 3.2 Structure checks and their cost

`n` = number of sites in the function, `V`/`E` the CFG. One 3-state reachability
per site (`01` §1.4) gives the `Live` and state bitsets:

| Check | Cost |
| --- | --- |
| V1/V2/V5/V6 shapes | O(1) per instruction |
| V3 re-entry | O(1) per site from its state bitsets |
| V4 renewal | O(1) per use from the ancestors' state bitsets + local resolution |
| `Overlap(a,b)` | O(1) bitset test after the O(n·(V+E)) precomputation |
| `LiveAt(s,p)` | O(1) bitset test |
| V7 certificate | O(shared pairs) tests (plus the precomputation) |
| layout | greedy packing: O(n²/64) bitset word operations + the precomputation |

The precomputation is one 3-state BFS per site, O(n·(V+E)) time and
O(n·V/64) words of memory, computed once per function when the first query is
made; the pass manager's analysis invalidation governs its lifetime. There is
no per-pair product and no use-walking.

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

1. if the callee body contains any address observation of a pointer that is
   not one of its own sites, collect **all address-observed caller sites**
   (`captures(address)` narrows the set);
2. for each such caller site, delete the ends that could execute before the
   inlined region is finished on some path (deleting an end is an extension),
   so the site contains the whole inlined region. (No opener movement is
   needed: any handle used in the callee is defined before the call, hence
   before the inlined region — SSA dominance.)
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
