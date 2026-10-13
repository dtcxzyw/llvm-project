# 01 — Model

## 1.1 Entities

| Entity | IR carrier | Owns |
| --- | --- | --- |
| **Site** | `frame.local` instruction | storage (one frame slot per activation), the static live-range region |
| **Instance** | one dynamic execution of the site | a fresh token: access validity and provenance |
| **Handle** | the SSA value `%p` returned by the site | activation, root site, constant offset, instance token |
| **Renewed site** | `frame.local …, renew(%q)` | a fresh instance nested in `%q`'s storage at `%q`'s address |
| **`distinct`** | monotone attribute on a root site | "never co-located with anything" |

There is **no object value**. The handle is used for accesses while its token is
live and for address computation always. The site — not a value — is what the
layout places and what reuse moves.

## 1.2 IR surface

```llvm
; A root scope: storage identity + live range + access handle.
%p  = frame.local [64 x i8], align 16 [, distinct]
  store i64 7, ptr %p
  %q = getelementptr i8, ptr %p, i64 8
  call void @use(ptr %p)
frame.end %p

; Same storage, new lifetime (C++ placement new, union member, refresh):
%s  = frame.local [64 x i8], align 16
%t  = frame.local [8 x i8], align 8, renew(%s)      ; nested in %s, address = &%s
  store i32 1, ptr %t
frame.end %t

; New lifetime at an offset inside an existing storage:
%u  = frame.local [64 x i8], align 16
%v0 = getelementptr i8, ptr %u, i64 16
%v  = frame.local [16 x i8], align 8, renew(%v0)     ; address = %v0
frame.end %v
```

Rules of the surface:

- `frame.local` carries a type, an alignment and an address space like
  `alloca`; it is a scope *opener*, not an entry-time allocation instruction —
  the storage is allocated in the frame once per activation, the instruction
  marks where the lifetime begins (it may sit inside a loop, a branch, a
  landing pad).
- `frame.end %p`: `%p` is directly the result of a `frame.local` (no
  `phi`/`select`/`bitcast`/GEP/`freeze`) or `poison`. There may be several ends
  for one site (one per exit path). **A missing end widens**: the instance
  stays live to function exit. An end also ends every live descendant renewal
  (R-END, `02` §2.2).
- `renew(%q)`: `%q` is a handle whose token is live (statically: `LiveAt`,
  §1.4), or a constant GEP of such a handle. The new site is nested in `%q`'s
  storage, its address is `%q`'s address, its extent must fit in `%q`'s scope,
  and **every use of the renewal — not only its opener — requires all of its
  ancestors to be definitely live** (V4). A renewal can therefore never
  outlive its parent.
- `distinct` only on root sites (renewals inherit the storage: a root that is
  never co-located with anything pins its whole family).
- All accesses, captures, `ptrtoint`s and calls use handles. Address
  computations (`getelementptr`, `ptrtoaddr`, `ptrtoint`, `icmp`, `select`,
  `bitcast`, stores of the pointer) are defined on dead handles too.

**C15 (a live range is a value).** Statically distinct live ranges are always
distinct sites — hence distinct SSA values with fresh provenance. A site
re-executed by a loop is *one declared range* (one source scope); its dynamic
instances are distinguished only by their fresh tokens, exactly as a loop
body's source variable is re-created per iteration. No value ever carries two
declared ranges.

## 1.3 The site is the storage identity

One site = one frame slot per activation. Therefore:

- **All dynamic instances of a site share the address.** A handle from
  iteration 1 and one from iteration 2 of the same site compare equal at equal
  offsets, even though their tokens differ; the old one grants no access.
- **A new lifetime at a possibly different address is a new site** (the
  layout may still co-locate it with the old one if `¬Overlap`).
- **A new lifetime at the same address is a `renew`**, whose address is pinned
  to its operand's.

This is the whole point of dropping the object: the address identity that used
to require a value (the `alloca` result) is now a static property of the
instruction site, and every same-address relation is an explicit `renew`
chain.

## 1.4 Exact static relations

There are no approximate may-facts anywhere in the model. All relations are
computed from **one 3-state reachability per site**:

For a site `s`, label every instruction `q` with the states in which `q` is
reachable from function entry (state `0` = `s` not yet opened, `1` = open,
`2` = ended; the opener does `0→1`, any `frame.end` of `s` does `1→2`; with
re-entry forbidden by V3, `2` is terminal for `s`):

```
Live(s)      = { q | q is reachable in state 1 }
LiveAt(s,p)  ⇔ p is reachable only in state 1        (all executions of p have s live)
Overlap(a,b) ⇔ opener(b) ∈ Live(a) ∨ opener(a) ∈ Live(b)
Reentry(s)   ⇔ opener(s) is reachable in state 1     (forbidden)
```

All four are **exact**:

- if some execution has both live at a point `t`, then along that path the
  later of the two openers occurs while the other is already open and has not
  ended before `t` (one contiguous interval per instance), so it lies in the
  other's `Live` set; conversely, the witnessing path makes both live at that
  opener;
- `LiveAt` is exactly "every path to `p` has `s` open": with several ends,
  "no end dominates `p`" is not sufficient (two ends on exclusive branches can
  both reach `p`); the 3-state reachability is exact;
- one opener per site and no re-entry make each instance a contiguous interval,
  which is what the characterization above relies on.

**Cost**: one 3-state BFS per site, `O(V+E)` each, `O(n·(V+E))` per function
and `O(n·V/64)` words of bitsets; after that every query is `O(1)`. No use
walking, no per-pair products.

## 1.5 Placement

One placement `Π` is chosen per activation, before any instruction:

- **M1 (byte and time)** — two sites whose extents share a byte and that are
  not ancestor/descendant of each other must not be simultaneously live
  (`Overlap` false). For root sites this is exactly "`Overlap` pairs have
  disjoint extents"; for a renewal and another site it follows from
  the parent chain (a renewal is live only inside its ancestors, V4): if a
  renewal overlapped another site in time, its root would too, so the roots
  would be disjoint and the renewal's bytes (inside the root) are disjoint from
  the other site.
- **M2** — a `distinct` root is disjoint from every other site and from every
  **live** foreign allocation (globals, heap, dynamic area). A dead foreign
  address is unconstrained (language-indeterminate).
- **M3** — the activation's frame is disjoint from globals, live heap, the
  dynamic-allocation area, and other live activations' frames.
- **M4** — alignment.

A `renew` site has no independent placement: its address is its operand's
address.

The machine quantifies over all valid placements; a folded constant is sound
exactly when M1/M2 force it in all of them. `Overlap` being exact means:

- no pair that can be simultaneously live is ever co-located (correctness);
- every pair that can never be simultaneously live **may** be co-located, and
  the layout's packing tries to place it there (no conservative relation
  blocks reuse).

## 1.6 Sharing is value-safe (the reset rule)

`frame.local` (and `renew`) **resets the bytes of its extent to `undef`** on
every execution. This is what makes M1 sufficient for value correctness: if
`¬Overlap(a,b)` for two roots and the layout co-locates them, then in any
execution at most one of the two (and of their families: a renewal is live only
inside its ancestors, V4) is live at a time; a read through the live root
happens after its opener (or after a renewal's opener, which also resets the
read bytes), and any write by the other family either happened before that
opener (and was reset) or happened while the reading site was not live
(impossible while it is live). No value can flow from a dead family's bytes
into a live one's read. (`02` §2.6 L3 proves this.)

## 1.7 Examples

### `#45725` shape

```llvm
%a = frame.local i32
%b = frame.local i32
%ra = getelementptr ...        ; use %a
%rb = ...                      ; use %b
; %a's and %b's scopes are disjoint, or they overlap:
```

- If the scopes can be simultaneously live (`Overlap`), M1 separates them and
  `icmp eq` folds to `false`.
- If they can not, the layout may co-locate them and the comparison is left
  alone; every observation channel reads the same `Π`, so the program cannot
  observe the inconsistency the old model produced.

### Overlapping lifetimes (`#132085` shape)

Both scopes are live at the same time (`Overlap`), so the layout must separate
them; no pass may shrink a declared scope of an address-observed site, so the
first-use-style merge that caused the bug cannot happen.

### Inlined self-assignment (the measured 7zip fold)

After inlining, the caller's `this` site is live across the inlined region and
the inlined temporary's site is inside it → `Overlap` → `icmp eq` folds to
`false`, with no instruction written. The layout separates them in every
placement, so an out-of-line copy observes `false` too.

### A loop local

```llvm
loop:
  %p = frame.local i32
  store i32 1, ptr %p
  call void @use(ptr %p)
  frame.end %p
  br i1 %again, label %loop, label %exit
```

One site; a fresh token per iteration; all iterations share the slot's address;
a handle leaked from iteration *i* cannot access iteration *i+1*'s bytes.

### Refresh with a stable address (Rust, placement new)

A second `frame.local` for the refreshed variable is a *new site*: the layout
may co-locate it with the old one (`¬Overlap`) or not; addresses across a
refresh are only guaranteed equal if the frontend uses `renew` (or an enclosing
site). This is the explicit encoding of rustc's choice.

## 1.8 Boundaries

- **Dynamic allocas / VLAs / `stacksave`-`stackrestore`** are out of the
  model; they keep the shared semantics (`02` §2.3). A dynamic alloca whose
  size becomes constant and which is moved to a frame slot becomes a site; the
  promotion must give it a scope (a `renew`-style reset per former execution
  point) and preserve old address facts (`05` §5.4).
- **Foreign storage** (`byval`, `sret`, arguments, globals, heap) is the
  shared model; comparisons against it do not fold (`04` F5b/F9).
- **Non-integral pointers / ptrauth / CHERI** are out of scope.
- **Sub-extents** do not exist: a site is atomic; field-level lifetimes are
  separate sites (address-unobserved objects) or `renew` chains.
