# 01 — The Model

This document defines the entities of the model, the IR surface, the static
facts that the compiler derives from the IR, and the rules that a stack layout
must obey. Everything later in the document set refers back to these
definitions.

## 1.1 Entities

A **site** is one `frame.local` instruction. It denotes a single frame slot per
activation and therefore owns both the object's storage and its address
identity. Executing the instruction produces a **handle**, which is an ordinary
SSA value that carries the owning activation, the site, a constant offset, and
a fresh instance token. All dynamic executions of a site share one address;
each execution has its own token, so the same site can serve many lifetimes
(such as the iterations of a loop) without any of them observing the values or
the validity of another.

A **scope** is the region opened by `frame.local` and closed by `frame.end`.
It is the language lifetime of the object as declared by the frontend. It
determines which accesses through the handle are valid, and it is the region
during which the language requires that this object's address not coincide with
another live object's address. Several ends are allowed, one for each exit
path, and a missing end widens the scope to the function exit.

A **renewal** is a `frame.local` instruction with a `renew` operand. It opens a
new lifetime in the storage of a live handle, at the same address, with a fresh
token. It expresses placement new in C++, a union member becoming active, or a
refresh of a local in the Rust sense. The renewed site is nested inside its
parent's scope, and, as explained in section 1.6, no use of it may run after
any of its ancestors has ended.

Two sites **conflict** when, if they shared bytes, some execution could read
through one of them and observe a write through the other. The conflict
relation is computed exactly from the sites' accesses by tracking which of the
two sites was the last writer of the shared bytes. It is used only to decide
whether storage may be shared, and it is not part of the step semantics; the
semantics of an access depends only on the scope.

A site is **observed** when its handle can reveal its address: an `icmp`
against any pointer, a `ptrtoint` or `ptrtoaddr`, a call that may capture the
address, a store of the pointer into memory, or a return of the pointer.
Observability is a property of the current IR and is recomputed whenever a
transformation needs it, in the same way existing escape predicates such as
`PointerMayBeCaptured` are recomputed.

Finally, **`distinct`** is a monotone attribute that a frontend may place on a
root site to demand that its address differ from every other site's address for
the whole activation. It is the escape hatch for language guarantees that are
stronger than the identity rule provides, such as garbage collector roots that
must remain unique.

## 1.2 The IR surface

```llvm
; A root scope: storage identity, live range, and access handle.
%p  = frame.local [64 x i8], align 16 [, distinct]
  store i64 7, ptr %p
  %q = getelementptr i8, ptr %p, i64 8
  call void @use(ptr %p)
frame.end %p

; A new lifetime in the same storage, at the same address.
%s  = frame.local [64 x i8], align 16
%t  = frame.local [8 x i8], align 8, renew(%s)
  store i32 1, ptr %t
frame.end %t

; A new lifetime at a constant offset inside an existing storage.
%u  = frame.local [64 x i8], align 16
%v0 = getelementptr i8, ptr %u, i64 16
%v  = frame.local [16 x i8], align 8, renew(%v0)
frame.end %v
```

The following rules hold for the surface.

- `frame.local` carries a type, an alignment and an address space, like
  `alloca`. It is a scope opener, not an entry-time allocation: the storage is
  reserved in the frame once per activation, while the instruction says where
  the lifetime begins and may sit anywhere in the function, including inside a
  loop or a branch.
- `frame.end` takes exactly the result of a `frame.local` or `poison`. It may
  not take a `phi`, a `select`, a `bitcast`, a GEP or a `freeze`, because the
  end must identify a unique scope; a pass that cannot preserve this clones or
  widens the scope instead of repointing the end.
- `renew` takes a handle of this function, or a constant GEP of one, whose
  token is definitely live at the renewal point. The renewed extent must fit
  inside the parent's extent, and every use of the renewal, not only its
  opener, requires all ancestors to be definitely live.
- `distinct` appears only on a root site with a non-zero, fixed size.

Address computations (`getelementptr`, `bitcast`, `ptrtoaddr`, `ptrtoint`,
`icmp`, `select`, and stores of the pointer) are always defined, including on
handles whose scopes have ended. Only accesses care about liveness.

## 1.3 The scope relation

The scope relation answers "can these two sites be live at the same time?" and
"is this site definitely live at this instruction?". Both questions are decided
from the control-flow graph alone, by a three-state reachability per site. The
states of a site are `0` for "not yet opened", `1` for "open" and `2` for
"ended". Executing the opener takes `0` to `1`, executing any end takes `1`
to `2`, and a second opener while the site is already open is a re-entry, which
the verifier rejects. Because a site has one opener and no re-entry, every
instance is a single contiguous interval, which is the property the rest of
this section relies on.

For a site `s`, let `Live(s)` be the set of instructions that are reachable
from the function entry in state `1`. The following definitions are exact, and
the reasoning is given below them.

- **Definitely live at a point.** `LiveAt(s, p)` holds when the instruction
  `p` is reachable only in state `1`, that is, every execution that reaches `p`
  has an instance of `s` open. Reachability in states `0` or `2` is a witness
  that some execution reaches `p` without `s` being open.
- **Scope overlap between two sites.** `Overlap(a, b)` holds when some
  execution has an instance of `a` and an instance of `b` open at the same
  time. This is equivalent to
  `opener(b) ∈ Live(a) or opener(a) ∈ Live(b)`. To see the equivalence,
  suppose an execution has both open at some point. Then the later of the two
  openers on that path executes while the other is already open and has not
  ended, so that opener belongs to the other site's `Live` set. Conversely, if
  `opener(b) ∈ Live(a)`, then there is a path on which `a` is open when `b`
  opens, so both are open at that moment.
- **Re-entry.** `Reentry(s)` holds when `opener(s)` is reachable in state `1`,
  which means that some execution reaches the opener while an earlier instance
  is still open.

The reason `LiveAt` is defined this way rather than as "the opener dominates
`p` and no end dominates `p`" is that the simpler condition is wrong when a
site has several ends: two ends on exclusive branches can both reach `p`
without either of them dominating it, and then every execution of `p` finds the
site already ended. The three-state reachability is exact.

## 1.4 The conflict relation

The conflict relation answers the storage question: if two sites shared bytes,
could a read through one of them observe a write through the other? A **write**
is a store, a `memcpy` destination, a `memset` destination or any other
instruction that changes the shared bytes; a **read** is a load or the source
of a copy.

A conflict between two sites exists when some execution reaches a read through
one site that covers a shared byte and the most recent write to that byte came
from the other site. This definition is exact, and it is the right one for
sharing because it also covers writes that are never read by their own site:
a dead store into one object must not silently overwrite the bytes that the
other object is about to read.

The relation is computed exactly. For a candidate pair, a small product
automaton over the instructions that write or read the bytes that the two
extents would share tracks three states, namely "no write yet", "the last
writer is the first site" and "the last writer is the second site"; a read
through one site while the last writer is the other is the conflict event.
The automaton has the size of the control-flow graph and is evaluated per
candidate pair, with caching inside the pass. A conservative may-liveness
bitset can serve as a negative prefilter, because it can prove that the two
sites never have values in flight at the same point, but every positive
answer used by the layout is re-checked with the exact automaton. Section 3 of
`03` gives the algorithms and their cost.

## 1.5 Observability

Observability is the third static fact. A site is observed if any instruction
in the current IR can learn its address, where the list is deliberately
conservative: `icmp` with the handle as an operand, `ptrtoint` or `ptrtoaddr`
of the handle or of a derived pointer, a call that receives the handle and is
not known not to capture the address, a store of the handle into memory, and a
return of the handle. Address computations such as `getelementptr` do not
observe anything by themselves; they just carry the address further.

The reason observability is conservative is that an address that escapes
through memory or through an opaque call may be compared later in a place the
compiler cannot see. Treating any such escape as an observation is the only
sound choice without interprocedural reasoning, and `captures(address)`
narrows it when available.

## 1.6 The placement rules

A **placement** assigns each root site an extent in the activation's frame.
One placement is chosen for the whole activation, before the first instruction
executes, and every observation in that execution reads it. A placement is
valid when all of the following hold.

1. **Value rule.** Two sites that conflict, in the sense of section 1.4, have
   disjoint extents. This is what guarantees that a read through a site can
   never observe a write through another site that shares its bytes.
2. **Identity rule.** Two observed sites whose scopes can overlap, that is,
   with `Overlap(a, b)`, have disjoint extents. This is the language's rule
   that two live objects have distinct addresses, enforced for exactly those
   pairs for which the address can be seen.
3. **Exposure rule.** While the scope of an observed site `e` is live, no
   other site accesses the bytes that it shares with `e`. The reason is that an
   address that escaped may be used to access `e`'s bytes at any point while
   `e`'s scope is live, and such an access must not read or overwrite another
   object's data.
4. **`distinct`.** A site marked `distinct` is disjoint from every other site.
5. **Frames and alignment.** The activation's frame is disjoint from globals,
   live heap allocations, the dynamic allocation area and other live
   activations' frames, and every extent respects its alignment.

A renewal does not receive its own extent: its address is its operand's
address. The rules above apply to the root site of a renewal chain, and the
containment of the renewal inside its parent's extent and scope is checked
statically.

The machine quantifies over all valid placements, so a folded constant is
correct exactly when the rules force it in every placement. The only
conservative element of the rules is the identity rule's "observed"; every
other condition is exact.

## 1.7 Examples

### Declared at the top, filled by two loops

```cpp
void f() {
  int a[100];
  int b[100];
  for (int i = 0; i < 100; ++i) a[i] = i;
  for (int i = 0; i < 100; ++i) b[i] = i;
  // no address of a or b is ever taken or compared
}
```

The frontend emits an honest whole-block scope for each array. Neither site is
observed, so the identity and exposure rules do not apply. No read through one
of the arrays can observe a write through the other, because the writes and
reads of `a` all happen before the writes of `b`, so the two sites do not
conflict and the value rule permits sharing; the layout is free to place the
two arrays at the same offset. The frontend needed no escape analysis and no
early scope ends.

If the function later reads `a` after the second loop, then that read would
observe `b`'s most recent write to the shared bytes, the two sites conflict,
and the value rule forces the objects apart. That is the correct outcome.

### The `#45725` shape

```llvm
%ra = frame.local i32
%rb = frame.local i32
; ... the scopes are disjoint in time ...
%c = icmp eq ptr %ra, %rb
```

The comparison observes both sites. If `Overlap(%ra, %rb)` holds, the identity
rule forces them apart, and the comparison can be folded to `false`. If the
scopes cannot overlap, neither rule forces separation, the comparison is left
alone, and at run time it reads the placement, which is the same placement that
every other observation in the execution reads.

### The `#132085` shape

The accesses interleave, so a read through one site would observe a write
through the other, the value rule forces separation, and no pass can shrink a
scope of an observed site to undo it.

### The C5 shape

`p_x = &x; p_y = &y;` where `x` and `y` live in disjoint inner scopes, followed
by `return p_x == p_y;`. Both sites are observed through the stores. However,
their scopes cannot overlap, so the identity rule does not fire, and no read
through one can observe a write through the other, so the value rule permits
sharing. The final
comparison reads the placement: it may print `true` when the objects are
coalesced, and that is permitted by the language, because pointers to objects
whose lifetimes have ended may compare equal.

### A loop-local

```llvm
loop:
  %p = frame.local i32
  store i32 1, ptr %p
  call void @use(ptr %p)
  frame.end %p
  br i1 %again, label %loop, label %exit
```

One site with one scope; every iteration gets a fresh token, while all
iterations share the slot's address. A handle leaked from an earlier iteration
can compute addresses but cannot access the later iteration's bytes, because
its token has ended.

### Placement new and union members

```llvm
%buf = frame.local [64 x i8], align 16
%obj = frame.local [16 x i8], align 8, renew(%buf)
store i64 0, ptr %obj
frame.end %obj
```

The renewed site has the buffer's address and a fresh token, and it is nested
inside the buffer's scope. If the buffer's scope ends while `%obj`'s scope is
still live, the verifier rejects the program, so a renewal can never outlive
the storage it uses.

## 1.8 Boundaries

- **Dynamic allocations.** `alloca` with a run-time size, `alloca` outside the
  entry block, and the `stacksave` and `stackrestore` region are outside the
  model. They keep the shared semantics: each execution allocates fresh
  storage, the storage is disjoint from the static frame while live, and no
  site, scope or `renew` is attached to it. A dynamic allocation may be
  promoted to a site only when its per-instance address is not observable, as
  described in `05` section 5.4.
- **Foreign storage.** `byval` arguments, `sret` return slots, globals, heap
  allocations and pointers coming from opaque calls follow the shared memory
  model. The model contributes no new facts about them; a comparison against
  them is folded only through the permanent cross-class facts described in
  `04`.
- **Sub-extents.** A site is atomic. A lifetime that covers only part of an
  aggregate is expressed either by a separate site (which the frontend or a
  splitting pass creates for an unobserved object) or by a renewal at a
  constant offset inside an existing storage.
- **Zero-size and variable-size types.** A site must have a fixed, non-zero
  size. Zero-size objects have no observable identity and are left in the
  shared model; scalable vector types are rejected.
- **Address spaces.** Sites of different address spaces are placed
  independently and are never related by `Overlap`, value conflicts or
  renewals.
- **Non-integral pointers, pointer authentication, CHERI.** These are part of
  the shared model and are out of scope here.
