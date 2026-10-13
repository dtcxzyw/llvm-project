# 01 — Model Overview

ESC (Explicit Separation Constraints) has three concepts plus one flag:

| Entity | IR carrier | Owns | May change |
| --- | --- | --- | --- |
| **Object** | `alloca` (`llvm.structured.alloca`) | storage, address identity | never (one object per activation) |
| **Range** | `%r = llvm.frame.range(%obj)` … `llvm.frame.end(%r)` | access validity, provenance, freshness | may be **extended**; shrinking needs a no-access proof; dead-code deletion widens rather than removes |
| **Constraint** | `call void @llvm.frame.separate(ptr %a, ptr %b)` | one pairwise inequality *commitment* | may be added (monotone); never removed while the objects exist |
| **`distinct`** | monotone flag on the object | absolute uniqueness (frontends) | may be added; never removed |

The only committed address fact is a `frame.separate` constraint; everything
else about addresses is derived from the placement (`Π`, `02` §2.5) and from
the range declarations.

## 1.1 IR surface

```llvm
; Objects: address identity and storage. `distinct` is optional.
%a = alloca [64 x i8], align 16
%b = alloca [64 x i8], align 16, distinct      ; never co-located with anything

; Live ranges: one fresh SSA value per activation; the access handle.
%ra = call ptr @llvm.frame.range(ptr %a)
  store i64 7, ptr %ra
  call void @use(ptr %ra)
call void @llvm.frame.end(ptr %ra)

; Commitments written by folds (or by a frontend that must guarantee something).
call void @llvm.frame.separate(ptr %a, ptr %b)   ; addr(a) != addr(b), always
```

Rules of thumb:

- **Resolution** (`02` §2.2.4) is the only way any rule learns which object a
  pointer derives from: casts, constant GEPs/`ptradd`, and `phi`/`select` of one
  object. It never walks memory or calls, so every static rule stays local.
  Unresolvable pointers never fold; constraint operands must resolve uniquely.
- **Address-only uses** may use the object value: `getelementptr`, `ptrtoint`,
  `ptrtoaddr`, `icmp`, `select`, `bitcast`, stores of the pointer, calls.
  Address computations are pure and may move across every range boundary.
- **Accesses** use a pointer whose provenance is a live range of the object, or
  the object value itself when the object has no explicit range (the implicit
  whole-function range). An object value never grants access while explicit
  ranges exist (`03` §3.3.8).
- `frame.end`'s operand is the range value itself (no GEP/phi/select/cast);
  re-entering a range site while its instance is live is UB and verifier-rejected.
- `frame.separate`'s operands are object-derived pointers of this function
  (object bases, or constant GEPs) with unique resolution; identical offsets are
  rejected.
- `frame.separate` is **entry-scoped**: a declaration read once by R-ENTRY
  (`02` §2.2.3), not a runtime assertion. The instruction is side-effecting
  (generic DCE keeps it) but its step is vacuous; the canonicalizer hoists
  stragglers into the entry block and deduplicates them, and never deletes the
  last constraint for a pair. All three intrinsics are erased at instruction
  selection.
- `frame.range`/`frame.end` are declared like the lifetime markers they replace
  (`IntrArgMemOnly`) plus an explicit write effect, so they are never
  trivially dead; the object-extent precision is supplied by the hooks and
  ports enumerated in `06` §6.3.1. All three intrinsics are erased at
  instruction selection.

## 1.2 What the model guarantees

1. **Forced difference.** Objects covered by a `frame.separate` constraint or
   `distinct`, and objects whose ranges may be simultaneously live (M1), have
   disjoint extents, hence different addresses. `icmp eq` may be folded to
   `false` under the existing in-bounds side conditions.
2. **Possible equality.** Otherwise the placement may co-locate them or not;
   the choice is fixed per activation and every observation reads it, so equal
   integers, equal `memcmp`, `u - v == 0`, pointer comparisons, hashing and
   out-of-line comparisons all agree.
3. **Fold stability.** A fold that needed a commitment inserted a permanent
   `frame.separate`; no later transformation can invalidate it.
4. **Freshness.** A pointer from a dead range never grants access to a later
   range of the same object; an integer exposed by `ptrtoint` admits only the
   range instances live at the exposure.
5. **No zapping.** The end of a range removes access only; address computation
   on dead values stays defined.
6. **Reuse.** Objects whose ranges cannot be simultaneously live may share
   storage, as computed by the layout; objects whose ranges overlap never do.
7. **Declared lifetimes are respected.** Transformations may extend ranges;
   shrinking is allowed only under the conditions of `02` §2.6.3 (no removed
   access, and an address-unobserved object), and object identities may change
   only for address-unobserved objects (`02` §2.6.4).

**Why accesses need a range value.** The object pointer exists for the whole
activation and cannot express "this pointer belongs to *this* live period only".
If it granted access whenever any range is live, a pointer from an old period
would silently reach the new period's bytes, `ptrtoint` exposures could not be
bound to a period, and use-after-scope/`StorageDead` semantics would not be
derivable. The whole-object case is the default: an object with no explicit
range *is* its own whole-function range.

## 1.3 Examples

### The `#45725` shape

```llvm
%ps = alloca i32
%qs = alloca i32
%p = call ptr @llvm.frame.range(ptr %ps)
call void @llvm.frame.end(ptr %p)
%q = call ptr @llvm.frame.range(ptr %qs)
%c = call i1 @compare(ptr %p, ptr %q)        ; opaque: never folds
br i1 %c, label %A, label %B
A:
  %c2 = icmp eq ptr %p, %q                   ; ranges are disjoint -> no fold
```

The ranges are disjoint, so `%p` and `%q` may be co-located; `%c2` is not
folded, and both `@compare` and `%c2` read the same placement: the program can
print `f(true); f(true)` or `f(false); f(false)`, never today's mixed pair
(verified). If a frontend *wants* the fold, it emits `frame.separate(%ps,%qs)`;
then the comparison folds and the placement must separate them.

### Two overlapping ranges (`#132085`)

```llvm
%a = alloca [1000 x i8]
%b = alloca [1000 x i8]
%ra = call ptr @llvm.frame.range(ptr %a)
%rb = call ptr @llvm.frame.range(ptr %b)
call void @g(ptr %ra)
call void @llvm.frame.end(ptr %ra)
call void @g(ptr %rb)
call void @llvm.frame.end(ptr %rb)
%same = icmp eq ptr %ra, %rb
```

`%ra` and `%rb` are simultaneously live, so `MayOverlap` holds, the placement
must separate the objects, and the comparison folds to `false`. The
clobbering-store reproducer is impossible. The backend's first-use shrink
(the direct cause) is deleted.

### The inlined self-assignment (the measured fold)

After inlining, `%this` and `%s` are objects whose ranges overlap at the
comparison. The mutating fold inserts `frame.separate(%this,%s)` and replaces
the comparison with `false`; the layout must separate the objects, so any
out-of-line copy observes `false` as well. This is the `7zip`
(`rust#107975`) fold, now justified by an instruction in the IR.

### A loop local

```llvm
loop:
  %r = call ptr @llvm.frame.range(ptr %x)   ; fresh value per iteration
  store i32 1, ptr %r
  call void @use(ptr %r)
  call void @llvm.frame.end(ptr %r)
  br i1 %again, label %loop, label %exit
```

Each iteration gets a fresh token; a pointer leaked from iteration *i* cannot
access iteration *i+1*'s bytes (stale token → poison/UB), while address
computation on it stays defined.

### A local whose address is never observed

```llvm
%v = alloca i32
%r = call ptr @llvm.frame.range(ptr %v)
store i32 1, ptr %r
%l = load i32, ptr %r
call void @llvm.frame.end(ptr %r)
```
Nothing observes `%v`'s address (no `icmp`/`ptrtoint`/capture). mem2reg/SROA
may promote it, split it or delete it; nothing has to be preserved.

## 1.4 Design decisions (`research/problem/07-design-questions.md`)

| Question | ESC answer |
| --- | --- |
| Q1 identity | The object is the address identity; the range is the access/provenance identity. Cloning creates new objects/ranges; objects are never merged except when unobserved. |
| Q2 distinct vs share | A `frame.separate` constraint or `distinct` forces difference; otherwise the placement decides, consistently. Overlapping ranges are always separated (M1). |
| Q3 what is live | The declared ranges (opener → first executed end, or function exit). Endpoints are operands; no use-walking. |
| Q4 boundary semantics | Access outside a live range: load poison, store UB; address computation always defined; end on dead is a no-op; re-entry is UB and verifier-rejected. |
| Q5 commitment | One placement per execution; commitments are explicit permanent `frame.separate` instructions written by the folds that needed them. |
| Q6 zapping | Absent. |
| Q7 "must not coalesce" | `distinct`, or `frame.separate` against the objects of interest. |
| Q8 many ranges per variable | One object, many ranges; each range is a value. |
| Q9 verifier | Operand shapes, no re-entry, the layout certificate (`03`). No use-walking for lifetimes. |
| Q10 EH | Ends on cleanup paths; missing ends widen; unwinding ends all ranges of popped activations. |
| Q11 non-alloca memory | Out of scope; the heap model's `alloc_disjoint` is the analogue of `distinct`. |
| Q12 stack frame semantic | Objects are entry-block storage; promotion/heap moves remain legal because nothing claims physical stack — only that a placement exists. |
| Q13 provenance/address split | `icmp`/`ptrtoaddr` see addresses; provenance gates access; exposures snapshot the admitting instances. |
| Q14 tags/fat pointers | Addresses are `ptrtoaddr` values; non-address bits orthogonal. |

## 1.5 Relation to prior proposals (`research/problem/06` P1–P13)

| Prior | ESC |
| --- | --- |
| P1 content-only | Adopted for access semantics (range reset, poison loads); not as the whole model (the separation relation is explicit). |
| P2 prescriptive regions | Adopted: ranges are prescriptive declarations. |
| P3 canonical shapes | Adopted where producible (operand shapes, no re-entry); no balanced-bracket requirement. |
| P4 distinct-address tag | Adopted **per pair**, as `frame.separate`, and created by the fold itself. This eliminates P4's open problems: no global tag to merge, no per-alloca coarseness, no loss when a marker pair is deleted, no inlining multiplicity (the constraint clones with its operands). |
| P5 malloc/free nesting | Shape adopted (open/end values); no global nesting (placement is static). |
| P6 value/token markers | Adopted: `frame.range` is the value-producing marker; address computations stay on the object value. |
| P7 zapping | Rejected. |
| P8 two-block | Not needed. |
| P9 unobserved/unguessable | Guessing folds dropped; observedness appears only as a transformation precondition (`03` §3.3), never in the semantics. |
| P10 heap provenance | Aligned: `distinct` ≙ `alloc_disjoint` for stack objects; `frame.separate` is the per-pair form. |
| P11 balanced brackets | Not required. |
| P12 `StorageRefresh` | Expressible (end + range on the same object). |
| P13 backend stopgaps | Deleted: no first-use, no escape protection, no degenerate slots, no marker matching, no IR mutation in coloring. |

The essential new combination is: **(a) ranges as prescriptive access values,
(b) folds that read declared overlap and write an explicit pairwise constraint,
(c) reuse as the layout over declared ranges.** No global partition, no commit
pass, no wildcard states.

## 1.6 Terminology

- **object**: storage + address identity (`alloca`).
- **range / range instance**: the `frame.range` instruction / its dynamic
  occurrence; access, provenance and freshness carrier.
- **implicit range**: for an object without explicit ranges, the whole
  activation; the object value is the access handle.
- **constraint**: `frame.separate(a,b)` — permanent pairwise inequality.
- **`distinct`**: monotone object flag — never co-located with anything.
- **activation**: one dynamic execution of a function; owns `Π`.
- **placement (Π)**: the per-activation address assignment.
- **MayOverlap(o1,o2)**: some execution has byte-overlapping live ranges of both
  (the analogue of "the live ranges overlap").
- **layout**: the pass that co-locates objects whose ranges cannot overlap.
