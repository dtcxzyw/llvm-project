# 01 — Model Overview

This document introduces Address-Group Semantics (AGS): its entities, its IR
surface, its guarantees, and the design decisions behind them. The formal rules
are in `02-operational-semantics.md`; the verifier in
`03-verifier-and-well-formedness.md`.

## 1.1 The three entities

AGS takes the three things that today's `alloca` + `llvm.lifetime` conflates and
makes them three separate concepts:

| Entity | IR carrier | Owns | May change |
| --- | --- | --- | --- |
| **Object** | `alloca` (and `llvm.structured.alloca`) | *storage*: size, alignment, address space; its address is a per-activation placement choice; **not** access validity | never (each object exists for the whole activation) |
| **Group / distinctness** | `llvm.frame.group()` token used as an `alloca` operand; `distinct` attribute | *address identity*: which objects are guaranteed to be at different addresses | groups may be **split** (finer) or assigned to uncommitted objects; never merged. `distinct` is monotone |
| **Live range** | `%r = llvm.frame.range(%obj [, off, size])` … `llvm.frame.end(%r)` | *access validity, provenance, freshness* | may be extended; may be shrunk only with a no-access proof (see §2) |

The separation of concerns is the whole design:

- Address equality/inequality is a property of **objects and their committed
  partition**, not of pointers, not of uses, not of markers.
- Access validity is a property of **live ranges** (fresh values), so a pointer
  from a dead range can never reach the storage of a later range even if the
  storage is reused.
- Reuse is a property of the **placement**, which is an implementation choice
  constrained by the committed partition and by the liveness of the ranges.

## 1.2 IR surface

```llvm
; One group token per may-share class; function-scoped, entry block only.
%g = call ptr @llvm.frame.group()

; Objects.  `alloca` keeps its syntax and meaning, and gains an optional
; group operand and/or a monotone `distinct` flag.
%a = alloca [4096 x i8], align 16, group %g          ; may share with %a's group
%b = alloca [64 x i8],   align 8,  group %g
%c = alloca i32,         align 4,  distinct          ; never shares with anything
%d = alloca i32,         align 4                     ; uncommitted (legacy / pre-commit)

; Live ranges.  A fresh SSA value with fresh provenance per execution.
%ra = call ptr @llvm.frame.range(ptr %a)             ; whole object
%rc = call ptr @llvm.frame.range(ptr %c, i64 0, i64 4)  ; sub-extent (SROA)
  store i32 7, ptr %ra                               ; access through the range value
  call void @use(ptr %ra)                            ; pass the range value
call void @llvm.frame.end(ptr %ra)                   ; end of this live range
```

Rules of thumb:

- **Address-only uses** may use the `alloca` value itself: `getelementptr`,
  `ptrtoint`, `ptrtoaddr`, `icmp`, `select`, `bitcast`, storing the pointer,
  passing it where only the address matters.
- **Accesses** must use a pointer whose provenance is a live range of the
  object, or (for an object with no explicit ranges) the object's own value,
  which is then its implicit whole-function range.
- A `frame.end` operand is always the range value itself (never a GEP, phi,
  select or bitcast): well-formedness is local.
- Re-executing an opener while its previous instance is live is UB and rejected
  by the verifier; `frame.end` on a dead range is a no-op, exactly like
  `llvm.lifetime.end` today.
- `distinct` is set by the producer or by `frame-commit` (monotone option); it
  is never added by a folding transform. The default commit uses **different
  groups**, not `distinct`, for every fold it enables (see `02` §2.7.1).

**Why accesses need a range value.** The object pointer exists for the whole
activation, so it cannot express "this pointer belongs to *this* live period
only". If it granted access whenever any range of the object is live, a pointer
from an old period would silently reach the new period's bytes, `ptrtoint`
exposures could not be bound to a period, and use-after-scope/`StorageDead`
semantics would not be derivable (the model and the sanitizer instrumentation
would disagree). Making the range value the access handle is what gives each
period its own freshness and invalidation point. The whole-object case is fully
supported: an object with no explicit ranges *is* its own whole-function range,
and `frame.range(%obj)` with no sub-extent covers the entire object.

## 1.3 What the model guarantees

Let `o1`, `o2` be two objects of one activation, and `p1`, `p2` pointers derived
from them (same offsets). The guarantees are:

1. **Forced difference.** If `o1`, `o2` are in different (non-⊥) groups, or
   either is `distinct`, or they are different storage classes, then
   `addr(p1) ≠ addr(p2)` in every execution whenever the comparison is
   in-bounds (the offset/size side conditions are the existing
   `computePointerICmp` ones). `icmp eq` may therefore be folded to `false`.
2. **Possible equality.** If `o1`, `o2` are uncommitted or share a group, then
   the placement may give them the same base (or not), but the choice is made
   once per activation and every observation reads it: equal integers, equal
   `memcmp`, equal pointer comparisons, `u - v == 0`, hashing, comparisons in
   another function or in a loop — all agree.
3. **Liveness separation.** Objects whose byte-overlapping ranges can be
   simultaneously live on some path are never co-located, regardless of groups.
   (Placement rule M1; this is the language requirement "distinct live objects
   have distinct addresses".)
4. **Freshness.** A pointer obtained from a dead live range never grants access
   to a later live range of the same object, even if the address is reused; an
   integer obtained by `ptrtoint` admits only the range instances that were live
   at the exposure. Address *computation* on dead values remains defined.
5. **No zapping.** The end of a live range removes access only. `gep`,
   `ptrtoint`, `ptrtoaddr`, `icmp`, byte copies and comparisons stay defined,
   and their values are the placement's values.

## 1.4 Examples

### 1.4.1 The `#45725` shape

```llvm
define void @src() {
entry:
  %ps = alloca i32
  %qs = alloca i32
  %p = call ptr @llvm.frame.range(ptr %ps)
  call void @llvm.frame.end(ptr %p)
  %q = call ptr @llvm.frame.range(ptr %qs)
  %c = call i1 @compare(ptr %p, ptr %q)      ; out of line: never folds
  br i1 %c, label %A, label %B
A:
  call void @f(i1 true)
  %c2 = icmp eq ptr %p, %q                   ; may fold only if committed separated
  ...
```

- If `%ps` and `%qs` are uncommitted or share a group (the default: they never
  collide, so the commit merges them), `%c2` is **not** folded; at run time
  `@compare` and `%c2` both read the same placement: the program prints
  `f(true); f(true)` or `f(false); f(false)`, never the mixed pair that
  `opt -passes=instsimplify` produces today (verified in this checkout).
- If the partition separates them (a frontend request, `distinct`, or the
  optional cost-modeled policy of `05` §5.3), `%c2` folds to `false`, and the
  placement *must* separate them, so `@compare` also returns `false`.
  Consistent again.

### 1.4.2 Two objects with an overlapping declared lifetime (`#132085`)

```llvm
%a = alloca [1000 x i8], align 1
%b = alloca [1000 x i8], align 1
%ra = call ptr @llvm.frame.range(ptr %a)
%rb = call ptr @llvm.frame.range(ptr %b)
call void @g(ptr %ra)
call void @llvm.frame.end(ptr %ra)
call void @g(ptr %rb)
call void @llvm.frame.end(ptr %rb)
%same = icmp eq ptr %ra, %rb
```

`%ra` and `%rb` are simultaneously live between the second `frame.range` and the
first `frame.end`, so the placement cannot co-locate `%a` and `%b`, and the
verifier rejects any layout that does. The `store volatile i32 42` clobber
reproducer of `#132085` is impossible for the same reason. The backend knob
`stackcoloring-lifetime-start-on-first-use` (the direct cause of the bug) is
deleted.

### 1.4.3 The inlined C++ self-assignment (the measured fold)

After inlining `operator=(const S&)`, the comparison is between two caller
objects whose ranges are both live at the comparison (verified: a reduced
`Str::operator=` produces exactly this shape). The commit separates objects
that may collide, so the comparison folds and the layout really separates the
objects; the out-of-line or freshly inlined copies observe the same relation.
This is the fold measured as a regression when the disjoint-alloca assumption is
removed (`rust#107975`, `05` §5.2.1); AGS keeps it and gives it a justification
that lives in the IR.

### 1.4.4 A loop-local and two live periods

```llvm
loop:
  %t = call ptr @llvm.frame.range(ptr %tmp)
  store i32 7, ptr %t
  call void @use(ptr %t)
  call void @llvm.frame.end(ptr %t)
  br i1 %again, label %loop, label %exit
```

Each iteration opens a fresh range instance (fresh provenance); `%tmp`'s address
is the same in every iteration unless the commit decides to split things. A
pointer leaked from iteration *i* (address-only use) compared with `%t` in
iteration *i+1* may be equal or not, consistently: that is the "may or may not,
but coherently" rule, and it is what Rust's dangling-pointer comparisons need.

### 1.4.5 Rust `StorageLive`/`StorageDead`

- `StorageLive` → `frame.range`, `StorageDead` → `frame.end`.
- `StorageLive` on a live local ("refresh", PR #126154) → `frame.end` + a new
  `frame.range` (two periods of one object, one address), or two objects in one
  group if rustc wants a possibly different address. Both are expressible;
  neither forces pointer zapping.
- A pointer to the old period that is exposed to `ptrtoint` cannot access the
  new period (`#230810`'s question gets the answer "no" by construction).

## 1.5 Design decisions (the comparison grid of `07-design-questions.md`)

| Question (`07`) | AGS answer |
| --- | --- |
| Q1 identity | Object identity is the `alloca`; range identity is a fresh SSA value per activation. Neither is per instruction in the "cloning breaks it" sense: cloning an object creates a new object, cloning a range creates a new range (a new opener), and no pass may merge objects or groups. |
| Q2 distinct vs share | Different non-⊥ groups or `distinct`: always distinct. Same group or uncommitted: the machine's single placement chooses, consistently. Additionally, may-colliding ranges are never co-located (M1). |
| Q3 what is live | The declared ranges: a range is live from the execution of its opener to the first `frame.end` of that activation (or to function exit). No use-walking; the endpoints are operands. |
| Q4 boundary semantics | Access outside a live range: load → poison, store → UB. Address computation anywhere: defined. End on dead: no-op. Re-entry while live: UB (and verifier-rejected). |
| Q5 commitment | Two levels: one placement per execution (the machine's choice, read by all observations), one group partition per function (the compiler's commitment, read by all folds, refined only). |
| Q6 zapping | Absent (`04` C6). |
| Q7 frontend "must not coalesce" | `distinct` (absolute, including against uncommitted objects), or a fresh group (absolute once the module is committed; keeps all existing groups apart). |
| Q8 one variable, many ranges | One object, many `frame.range`s; each range is a value. One instruction, many activations (`parallel_alloca`): an object plus N range values or N distinct objects (see `06` §6.5). |
| Q9 verifier | V1–V5 in `03`; all local or reachability-based; no use-walking of allocations. |
| Q10 EH | `frame.end` on cleanup paths; missing ends widen; unwinding ends all ranges of popped activations; landing pads continue in the same activation. |
| Q11 non-alloca memory | Out of scope; groups are the stack instance of the heap model's `alloc_disjoint`. |
| Q12 is "stack frame" semantic? | Objects are entry-block storage; promotion to SSA values deletes the object; a promotion, a heap move or a register assignment is still allowed because groups and ranges do not claim "physical stack" — only that a placement satisfying M1/M2 exists. |
| Q13 provenance/address split | `icmp`/`ptrtoaddr` see addresses; provenance gates access; exposures snapshot the admitting range instances. |
| Q14 tagging/fat pointers | Addresses are `ptrtoaddr` values; non-address bits are orthogonal. |

## 1.6 Relation to the prior proposals (`06` P1–P13)

| Prior proposal | AGS relationship |
| --- | --- |
| P1 content-only (`memset(undef)`) | Adopted for access semantics (a fresh range resets bytes to undef; dead loads are poison) but not as the whole model: AGS adds the committed separation relation. |
| P2 prescriptive marker regions | Adopted, moved out of markers: the prescriptive object is the **range value**, and the address relation is the **group partition**; neither is a movable call on a pointer. |
| P3 syntactic restrictions | Adopted where producible (operand shapes, no re-entry) and rejected where not (no balanced-bracket requirement; arbitrary CFG allowed). |
| P4 distinct-address tag | Adopted as `distinct` **and generalized to groups**. Crucially, AGS never adds a tag at fold time: folds read; the commit/frontend writes. The P4 problems (fold is not a pure simplification; tags lost with empty pairs; inlining multiplicity) do not arise. |
| P5 `malloc`/`free`-style nesting | The shape (open/end pairs, fresh identity, no reuse of a dead object's storage observable through old pointers) is adopted; **global nesting is not required** because placement is static. |
| P6 value/token markers | Adopted: `frame.range` is the value-producing marker; the SSA problem (hoisting a GEP across a marker) does not arise because address-only pointers (`alloca` value, GEPs of it, `ptrtoint`) stay valid across markers. |
| P7 pointer zapping | Rejected (C6). |
| P8 two-block allocation | Not needed: the machine makes one placement per activation; the commitment is the partition. |
| P9 unobserved/unguessable | The sound half (unguessable folds) is dropped for stack objects; the analysis notion is used for pass obligations (split/merge/inline eligibility), never as a semantic precondition of a fold. |
| P10 heap allocator provenance | Aligned: groups ≙ `alloc_disjoint`-style properties; the top-level frame-disjointness axiom is shared. |
| P11 balanced brackets | No: ranges may be arbitrary CFG regions; only per-site non-re-entry is required. |
| P12 `StorageRefresh` | Expressible (end + range on the same object, or a new object in the same group); the address is stable across periods of one object (stronger than Miri, matches current LangRef). |
| P13 backend stopgaps | Deleted as semantics: no `lifetime-start-on-first-use`, no `ProtectFromEscapedAllocas`, no degenerate-slot regime, no `GetUnderlyingObjects` matching, no IR mutation in `StackColoring`. |

## 1.7 Scope and non-goals

- **In scope**: static stack objects, their liveness, their address identity,
  their storage reuse, the fold rules that follow, the verifier, the layout,
  inlining, EH, coroutines, sanitizer regions, the upgrade path.
- **Out of scope** (shared model, unchanged): heap `malloc`/`new` semantics and
  `#54002`-style guessing; `inttoptr` wildcard rules (AGS uses the shared
  model's); non-integral pointers, ptrauth, CHERI tags; dynamic allocas, VLAs,
  `stacksave`/`stackrestore` (kept exactly as today; AGS adds only the
  frame-region disjointness axiom); the memory model.
- **Not claimed**: that locals are physically on the stack (UCG#312); that
  addresses of dead objects are zapped; that `icmp` of dead pointers is
  deterministic across compilations (only within one execution).

## 1.8 Terminology

- **object**: the storage declared by an `alloca`/`structured.alloca`.
- **group**: a `frame.group` token; the may-share class.
- **distinct**: monotone flag; singleton "never co-located".
- **uncommitted** (⊥): object with no group and no `distinct`; may co-locate
  with any other non-distinct object; no folds.
- **activation**: one dynamic execution of a function; owns a frame and a
  placement.
- **range / range instance**: the static `frame.range` instruction / its dynamic
  occurrence; each instance has fresh provenance.
- **placement (Π)**: the per-activation assignment of addresses to objects.
- **commit**: the `frame-commit` pass that assigns groups (monotone).
- **MayCollide(o1,o2)**: there is an execution in which byte-overlapping ranges
  of both objects are simultaneously live.
