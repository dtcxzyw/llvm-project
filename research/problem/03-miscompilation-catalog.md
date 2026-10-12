# 03 — Miscompilation Catalogue

All known reproducer classes, with the source that reports them, the mechanism,
and the current status. The point of this catalogue is to show that the
contradiction is reachable from ordinary C, C++ and safe Rust code through many
different pass interactions — not only through the original IR test case.

Notation: "observed" means as reported in the linked issue at the time; some
reproducers are fragile and stop reproducing with unrelated pipeline changes.

## Class A — Inconsistent comparison results for the same pointers

### A1. The original #45725 IR (RalfJung, 2020; bugzilla 46380)

Two allocas `%p`, `%q` with disjoint lifetimes. `%p` is compared to `%q` twice:
once via a non-inlined `@compare` call whose result selects a branch, once
directly in each branch. `opt -instsimplify` folds the *direct* comparison
(and the comparison in the branch) but not the one inside `@compare`:

```llvm
define void @src() {
  %p = alloca i32
  %q = alloca i32
  call void @llvm.lifetime.start.p0i32(i64 1, i32* %p)
  call void @llvm.lifetime.end.p0i32(i64 1, i32* %p)
  call void @llvm.lifetime.start.p0i32(i64 1, i32* %q)
  %c = call i1 @compare(i32* %p, i32* %q)   ; survives
  br i1 %c, label %A, label %B
A:                                            ; p == q
  call void @f(i1 true)
  %c2 = icmp eq i32* %p, %q                   ; folded to false!
  call void @f(i1 %c2)
  ...
```

Result: a program that can only produce `f(true); f(true)` or
`f(false); f(false)` can produce `f(true); f(false)`. Mechanism:
InstSimplify's `haveNonOverlappingStorage` fold vs. the fact that the two
allocas may share storage (stack coloring) or may not, but must be consistent.
Status: open; canonical example.
Note: Alive2 flags the transformation ("Transformation doesn't verify!
ERROR: Source is more defined than target" style) only if the comparison is
treated as deterministic; Alive2's own model makes comparisons of
non-overlapping-lifetime allocas *non-deterministic*, so Alive2 accepts folding
to either value, which is exactly the ambiguity.

### A2. Safe Rust: two scoped arrays (rust#107975, JakobDegen, 2023)

```rust
pub fn foo() -> (usize, usize, bool) {
    let a: *const u8;
    let b: *const u8;
    { let v: [u8; 16] = [std::hint::black_box(4); 16]; a = &(v[0]); }
    { let v: [u8; 16] = [std::hint::black_box(4); 16]; b = &(v[0]); }
    (a as usize, b as usize, a == b)
}
```

Observed: `(140728325198984, 140728325198984, false)` — equal integers,
unequal pointers. With a second `println!`/`black_box(&a)`, the same expression
evaluates to `true`. Reported as `I-unsound` for Rust (breaking the guarantee
that `==` on pointers is deterministic), `P-high`.
Mechanism: EarlyCSE/InstSimplify folding `a == b` to false for distinct
allocas with disjoint lifetimes, while the integer values are identical
(stack coloring) and further optimization is inhibited by the opaque uses.

Related observations from the same thread:

- The pointer *and* the integer form can disagree in one execution
  (`a as usize == b as usize` is `false` while `a - b == 0`).
- The bug becomes a **segfault in safe code** via
  `arr.split_at_mut(a - b)` / `RefCell` indexing (reported by u/duckerude on
  r/rust): the code computes `i = a - b == 0`, and then uses `i` to index,
  while `assert_ne!(i, 0)` was optimized away; on rustc 1.66+ this segfaults.
- Reproduces on macOS aarch64, FreeBSD, OpenBSD in release mode.
- Works in debug builds; only optimized builds (and only with the right
  surrounding code) show the inconsistency.
- "Disabling inlining fixes the issue", "the presence of `black_box` changes
  which comparisons are folded" — i.e., the bug is sensitive to optimization
  context, which is itself the problem (C-external-bug tracked in
  rust-lang/rust#107975; LLVM-side #45725).
- The Rust issue tracks it as a *soundness* bug because safe Rust code may
  observe the contradiction; the LLVM-side intent is that `icmp` on pointers
  compares addresses and must be deterministic (RalfJung: "the desired
  semantics is that `==` ignores provenance … It should return true if the
  pointers indeed have equal addresses").

### A3. C/C++: two scoped locals compared via `uintptr_t` (Eli Friedman,
#45725 comment; "our representation of local variable lifetimes is wrong")

```c
void z(long*);
int a() {
    long raddr1, raddr2;
    { long r; z(&r); raddr1 = (long)&r; }
    { long r; z(&r); raddr2 = (long)&r; }
    return raddr1 == raddr2;
}
```

Clang/GCC/MSVC allocate the two `r` at the same address but fold the integer
compare to false. `gcc` and `clang` both do this. In C this is defensible via
the "pointer becomes indeterminate" rule (C11 6.2.4p2), but LLVM's own IR has
no such rule, and the integer values are stable, so the IR-level behavior is
still contradictory.

### A4. C11: integer arithmetic vs integer equality (andres-erbsen, #45725
comment 27, 2023)

```c
uintptr_t x, y;
{ int a[2]; x = (uintptr_t)a; }
{ int b[2]; y = (uintptr_t)b; }
uintptr_t equal = x == y;      // expected 0? observed 0 with -O
uintptr_t diff  = x - y;       // 0
return equal == diff;          // returns 1 with -O, 0 at -O0
```

The "longer version without inline asm" uses a struct return
(`struct pair { uintptr_t x, y; }`) and an `optnone` `launch_missiles()`, so it
is plain C11 with no extensions; `main` can call `launch_missiles()` or not
depending on optimization level. The reporter's use case is tools that prove C
programs against how real compilers execute them; "allocation patterns breaking
*integer* arithmetic is beyond what I can handle". The thread also shows
`-Xclang -disable-lifetime-markers` works around it.

### A5. LLVM #43687 (bugzilla 44342, 2019): integers whose difference is zero
compare unequal; and the `memcmp` variant

```c
unsigned long u, v;
{ int x[5]; u = (unsigned long)x; }
{ int y[5]; v = (unsigned long)y; }
printf("%lx %lx %lx %d\n", u, v, u - v, u == v);  // u==v, u-v==0, eq==0
```

The second variant stores the pointer bytes via `memcpy` and compares with
`memcmp`: the 2019 report had `memcmp(&u, &v, 8) == 0` fold to 0 while
`memcmp` itself returned 0. Re-run in this checkout the two agree
(`memcmp` returns 0, its comparison with 0 is true); that particular
observation was fixed by a later change, while the address comparison
inconsistency remains (A3/A4 and `reproducers/c/a5-memcmp.c`). Also reported
against GCC (PR 93010). efriedma: "non-aliasing doesn't mean non-equal … We
have to construct a different proof to simplify value comparisons" — and the
existing proof comment in InstructionSimplify "isn't considering stack
coloring as it currently exists in LLVM."

### A6. `ptrtoint` results stored and compared while the `icmp` is folded
(LLVM #60696, 2023, closed as duplicate)

The Rust #107975 reduced IR (JakobDegen): two `<16 x i8>` allocas `%v`/`%v1`
with disjoint lifetimes; their addresses are `ptrtoint`ed and stored into an
`sret` structure, and `icmp eq` of the two pointers is also stored. InstCombine
folds the `icmp` to `false` while the `ptrtoint` values are kept and will be
equal at run time. Note this fold comes from InstSimplify's
`haveNonOverlappingStorage` (not `foldAllocaCmp`): it ignores escapes and
lifetimes entirely, unlike `foldAllocaCmp` which at least requires no escape.
The reporter's summary: "Now you have two numerically equal integers that icmp
says are not the same."
Two refinements found while re-verifying: the *integer* comparison over
`ptrtoint`s can itself be folded back into a pointer comparison by
InstSimplify, so both observations may fold to the same constant (consistent
with each other, but wrong at run time if storage is reused); and if the
integer values go through memory so that they cannot be folded, the pointer
comparison folds while the integer comparison survives
(`reproducers/ir/07-ptrtoint-vs-icmp.ll`). A rule that only stops folding the
integer side is therefore not sufficient: the address decision has to be one
commitment for every observation form.

### A7. LLVM #34450 (aqjune, 2017) + rust#130388 (RalfJung, 2024): comparing
against *all* possible addresses folds to `false`

```c++
static void compare_to_all(uintptr_t i) {
  uintptr_t cur = 0;
  while (true) {
    if ((int*)i == (int*)cur) return;
    if (cur == UINTPTR_MAX) break;
    ++cur;
  }
  unreachable();
}
void test() { int i = 1; compare_to_all((uintptr_t)&i); }
```

Observed: `test()` compiles to `jmp unreachable()`. Mechanism:
`foldAllocaCmp`'s "single use" rule counts *syntactic* uses, not dynamic
evaluations; "there exists only one icmp instruction" is not the same as "the
comparison is evaluated once, for one guess". Rust equivalent (rust#130388):
walking `x.addr()` over `0..=usize::MAX` must find the local's address; LLVM
returns `false`.
The subtlety explored in both threads: a *single* comparison of an unescaped
local against an arbitrary value **may** be folded (the address is
non-deterministic but can be chosen by the compiler), but all comparisons in
the program must agree, and the address must not be choseable to be "all
addresses at once". RalfJung: "this can be justified … we can always put `a` at
an address that's different from `p` … (Of course it is important that `a` then
really does not actually live at address `p.addr()` -- if we can get
contradictions that way, that would still be a bug.)" orlp's follow-up tried to
build the contradiction and could not, which is why the issue is "P-low"; but
the pattern is the same semantic hole.
Status: #34450 still open (reproducer accidentally optimized away by an
unrelated change in clang 20); rust#130388 open, P-low, miscompile+unsound
labels. Re-verified in this checkout: `test()` compiles to a direct tail call
to `sink()` (the loop is proven to find the address), so the specific
reproducer no longer folds to `unreachable`; the `foldAllocaCmp` syntactic
proxy it relies on is still present (`reproducers/ir/08`).

## Class B — Storage merged even for overlapping lifetimes or live objects

### B1. StackColoring merges overlapping lifetimes (#132085, tmiasko, 2025)

```llvm
define void @f() {
  %a = alloca [1000 x i8], align 1
  %b = alloca [1000 x i8], align 1
  call void @llvm.lifetime.start.p0(i64 1000, ptr %a)
  call void @llvm.lifetime.start.p0(i64 1000, ptr %b)
  call void @g(ptr %a)
  call void @llvm.lifetime.end.p0(i64 1000, ptr %a)
  call void @g(ptr %b)
  call void @llvm.lifetime.end.p0(i64 1000, ptr %b)
  ret void
}
```

`llc -print-before/after=stack-coloring` shows `fi#1: dead` — the two 1000-byte
objects share one slot although the markers overlap for the whole `g(%a)`
call, and the addresses escape through `g`. With
`-stackcoloring-lifetime-start-on-first-use=0` the merge disappears.
Consequences shown in the same issue:

- A direct `icmp eq ptr %a, %b` between overlapping lifetimes returns 1 at
  runtime (`lli` with default options) instead of 0;
- with a second iteration of the loop, a *store to `%b`* clobbers `%a`, and a
  value read back from `%a` is 42 instead of 0: "Stores into one live alloca
  can clobber another live alloca";
- the "disjoint live range" inference ignores that `g` captured the address;
  the pass's "degenerate slot" heuristic does not apply because each alloca has
  exactly one marker pair.
The same failure mode was reported for GCC (gcc PR 119472, by tmiasko, with the
Rust reproducer and a C variant; still NEW; workaround `-fstack-reuse=none`).
Rust reproducer from the issue:

```rust
let mut a = MaybeUninit::<[u8; 100]>::uninit();
let mut c = false;
let mut i = 0;
while i != 1024 {
    let mut b = MaybeUninit::<[u8; 100]>::uninit();
    c = a.as_mut_ptr() == black_box(b.as_mut_ptr());
    i += 1;
}
black_box(a.as_mut_ptr());
assert!(!c);     // fails under -O: pointers to two live locals compare equal
```

This is the strongest evidence that even the *intended* invariant "overlapping
lifetimes ⇒ distinct addresses" is not implemented: `stackcoloring-lifetime-
start-on-first-use` is on by default and cannot simply be turned off (stack
size and optimization regressions; see `05`).

### B2. DSE removes the initialization, then StackColoring reuses the slot
(#126252, JonPsson1, 2025; #99887, 2024)

Both are C programs compiled for SystemZ (`-march=z15 -Os`) that print the
wrong result. Shape: a local variable's only remaining use is its address in a
comparison; DSE then deletes the store that initialized it (the value is not
observed), StackColoring considers the slot dead and *remaps the alloca's
address in the comparison to another slot*:

```
%17 = LA %stack.1.o, 0, %noreg        →   %17 = LA %stack.0.MainInt0, 0, %noreg
CGR %17, %2
```

"FI#0 should not be marked dead as there is a use of it, even just for
comparing the final address with another." `#99887` documents the same with
`-mllvm -no-stack-coloring` as workaround. efriedma on #126252: "Your
description sounds very similar to #45725."

### B3. Captured pointer compared after `lifetime.end` steals the address
(#95630, 2024; closed as duplicate)

C program reduced from a fuzzer. `%k` is written to a global `h` while live,
then compared (`icmp ne ptr %0, %j`) after `lifetime.end(%k)`. StackColoring
merges `%k` into `%j` (its live range ended, per L7/start-on-first-use), so the
comparison of the earlier-captured `%k` pointer with `%j` observes equality.
dtcxzyw: "This issue is fixed after I swapped `@llvm.lifetime.end.p0` marker
and `%cmp4.le = icmp ne ptr %0, %j`" — i.e. the correctness depends on the
*syntactic position of the marker relative to the comparison*, not on any
documented rule. nikic: "same issue as #45725, which is hard to fix."

### B4. `ptrtoint` round-trips compared across calls (#57725, 2023)

StackColoring merges `T_1` with `T_0` although the code takes
`ptrtoint i32* %T_i to i32`, stores the results to memory, and compares them
later (`icmp eq i64 %_addr_3, %sext_3`). This is the classic encoded-pointer
pattern (SmallVector-ish / runtime metadata); the issue is still open and was
reported to still reproduce on ppc64le in June 2026 while not reproducing for
another reporter on x86-64 — demonstrating the layout/ordering sensitivity.

### B5. LICM moves a comparison out of the loop, past the marker (cme, #45725
comment 35, 2025)

C fuzzer test case on ARM `-Os` (LLVM 16): "LICM sinks a compare of the
addresses of `l_823` (indirectly) of `l_825` outside the loop, outside of the
lifetime markers. Stack coloring ignores the 'begin' marker, by default, and so
for `l_825` it assumes the lifetime begins after the loop, after the scope of
`l_823`." The comparison result stored in a global is then wrong. On later
LLVMs the reproducer no longer works because InstCombine removes the comparison
earlier — again, accidental sensitivity.

## Class C — Lifetime markers themselves change behavior under optimization

### C1. InstCombine removes empty lifetime pairs, changing behavior (#131927,
tmiasko, 2025)

Given an alloca pair with *overlapping* lifetimes in the prefix followed by
*disjoint* lifetimes used for a deliberately obscured comparison
(`icmp ule`/`icmp uge`), InstCombine deletes the overlapping prefix pairs
("empty lifetime ranges"). After the removal the allocas' lifetimes no longer
overlap, so stack coloring is allowed to merge them, and the obscured
comparison can change value; Alive2 link in the issue:
<https://alive2.llvm.org/ce/z/Vo8GLq>. nikic investigated the "simplest fix of
not eliminating empty lifetime pairs for captured allocas", with benchmark and
compile-time results in
<https://github.com/dtcxzyw/llvm-opt-benchmark/pull/2778>. Status: open.

### C2. Behavior depends on code that never executes (#169361, tmiasko, 2025)

```llvm
%a = alloca ptr
%b = alloca ptr
start(%a); end(%a); start(%b); end(%b)
%1 = icmp ne ptr %a, %b
call void @llvm.assume(i1 %1)
br i1 %1, label %bb2, label %bb1
bb1:                       ; taken only if %a == %b — impossible under A1
  start(%a); start(%b); end(%b); end(%a)
bb2:
  ret void
```

It is invalid to replace `%1` with `1` (which `llvm.assume` and the branch
condition suggest) because doing so deletes `bb1`, and deleting `bb1` removes
the only place where the two lifetimes *overlap*; then coloring may give them
the same address and their *never-executed* path becomes reachable. The issue
title: "Behavior of lifetime intrinsics depends on code that is never
executed." Alive2 reports "Source is more defined than target". RalfJung:
"Related prior discussion: #45725."

### C3. GVN makes a dead load real (#194940, #132952)

`#194940` (2026, fixed): GVN load-PRE hoisted a load of `%s` above
`llvm.lifetime.start(%s)` into a cold block; formally the load should be
`poison` (`#157852`), so hoisting is wrong; MemoryDependenceAnalysis was
ignoring may-alias lifetime intrinsics. Under `-fsanitize=memtag-stack` the
hoist traps (the alloca is poisoned until `lifetime.start`). The thread also
records the follow-on inconsistency that *some* sanitizer instrumentation for
dead loads is not specifiable because the load is poison rather than UB.
`#132952` (2025, open): a larger Rust-derived example; dtcxzyw notes that after
`#157852` "loading from a dead alloca is no longer UB. However, the hoisted
load returns poison instead of undef. So it is still a miscompilation."

### C4. LICM moves loads/stores out of the lifetime; stores clobber live data
(#51838, Zhendong Su fuzzer, 2021)

The C program aborts at `-O1` (regression from 12.x). fhahn's reduction: LICM
hoists a load of and sinks a store to an alloca out of a loop, executing them
after the alloca's `lifetime.end`; "As a consequence, the backend will use the
same stack slot for `%e` and `%f`. I don't think the load is problematic, but
the store may trash a valid different stack value." nikic proposed: defines
loads from dead stack objects as poison (implemented later in `#157852`) and
noted that stores must remain UB, "so I guess LICM scalar promotion needs an
additional check to not use an unconditional store if it doesn't know that the
alloca is live." preames argued the opposite design direction: "Interpreting
lifetime intrinsics as changing whether the memory dereferenceable is a bad
idea … If we allow lifetime intrinsics to change that lifetime, *everything*
which moves code has to be aware of that, and we have a problem which is
current context-free which must become context-sensitive." Status: open; the
spec was adjusted (poison loads), and nikic's #157852 commit message still
names LICM store scalar promotion as the one transform violating the "stores
are UB" rule. **Re-verification caveat**: the original C reproducer is
invalid independently (the variable escapes its scope; fhahn in the issue),
and simple IR constructions with a marker-bracketed loop body are not
promoted in this checkout (the markers alias the alloca and block LICM).
Treat this item as a specification gap that currently has no live reproducer,
not as a reproduced miscompile.

### C5. MemCpyOpt inserts a `lifetime.end` inside a loop (#66403, 2023, open)

`MemCpyOptimizer` merges allocas and inserts `lifetime.end` at the
post-dominator of all uses; when the copies are inside a loop, the end lands in
the loop body ("BAD BAD BAD BAD" in the report), so the next iteration uses an
alloca whose lifetime has ended. khei4's analysis: "(1) merging `b` with
`tmp.ref` removes last `lifetime.end` for `b`, because no post-dominators
exist with the bailing out branch; (2) merging `tmp.ref`, with `tmp.ref5` by
widening the `tmp.ref5`'s lifetime, inserts `lifetime.end` to the
post-dominator of all uses, which is in the loop." The proposed fix needs loop
and post-dominator reasoning ("we can insert `lifetime.end` for all the last
uses for each execution path"). Same family as C1–C4: marker placement is
semantic, and the passes that must rewrite markers do not have the analysis to
do it correctly.

### C6. The comparison result depends on which pass sees which form

Several of the above ("swap the marker and the cmp", "add/remove a print",
"inline or not") are examples of the same meta-problem: correctness of the
program depends on the *location* of markers relative to instructions, which
optimizations are allowed to move freely in general, and which frontends and
inlining cannot always place well (see Class D).

## Class D — Frontend and ABI realities that make "just fix the markers" hard

### D1. Jumping over `lifetime.start` is legal C (#28641)

```c
void f(int cond) {
  if (cond) goto label;
  { int tmp;
  label:
    ptr = &tmp;
    res = *ptr;
  }
  ...
}
```

There is a path that reaches `lifetime.end(tmp)` without executing
`lifetime.start(tmp)`. Asan's use-after-scope could not unpoison. The thread
records efriedma's analysis that clang *cannot* in general insert matched
`lifetime.start`/`end` pairs: with computed goto/`indirectbr` it would need to
insert calls along unsplittable critical edges, worst case O(N*M) markers, or
CFG changes. This is the "control dependence without control flow" defect of
the intrinsics.

### D2. Inlining creates overlapping lifetimes and multiple live periods
(#132085, rust#107975 discussion)

When a callee with a local is inlined at several call sites (or in a loop),
the same `alloca` acquires several marker pairs; StackColoring then treats it
as "degenerate" (conservative) and stops reusing it — losing the optimization —
or, if the markers happen to be simple, multiplies a single alloca's
simultaneously-live "instances". nikic's arithmetic in rust#107975 for why
lifetime-aware folding is not stable: `if (C) { start(A); end(A); start(B);
end(B); } else { start(A); start(B); end(A); end(B); }` — after `C` is folded
and one branch deleted, the lifetimes no longer overlap, so a previously
invalid reuse becomes valid; the fold's precondition was consumed by another
optimization.

### D3. Clang cannot emit lifetimes for temporaries yet (real-world stack
bloat) — #43598, #68746, #68747

C++ code like

```cpp
struct test {
  test(test&&);
  void Extend(test v);
  int data_[4096];
};
test test_func(test t) {
  t.Extend(static_cast<test&&>(t));
  t.Extend(static_cast<test&&>(t));
  return t;
}
```

uses 32768 bytes of stack with clang vs 16392 with GCC, because the temporary
argument copies get no lifetime markers. The fix (D74094, re-landed in
clang-18, reverted again) is blocked partly on C vs. C++ temporary-lifetime
rules (C23 6.2.4p8: temporary-lifetime objects "need not have a unique
address") and partly on the marker semantics being unreliable. Coroutines
(coro frames are sized from stack usage) are a major victim

The same gap in Rust (#21786) shows the opposite failure mode: *too short*
lifetimes block transformations, and MemCpyOpt had to be taught to *extend*
lifetimes to optimize anyway.

### D4. Julia: emitting only `lifetime.start` after each alloca as an opt-in to
StackColoring's first-use semantics (JuliaLang/julia#62369, 2026)

Julia's codegen added `llvm.lifetime.start` immediately after `alloca` and
*never* `lifetime.end`; frame sizes drop 46–67% on hot functions
(`expand_forms_2`: 9696 B → 3168 B). The PR explicitly reasons: "the upstream
landscape is pretty messy w.r.t. the semantics here (e.g. #132085, #45725).
For now I suspect that LLVM is using the `llvm.lifetime` markers somewhat
intentionally as an opt-in for these slightly buggy (?) semantics." Julia
deliberately avoids markers where stack coloring would break GC root
liveness. This is the clearest evidence that the first-use semantics is relied
upon as a *feature* by a frontend, and that alloca semantics affect downstream
runtime correctness models (GC frames).

## Class E — Adjacent, same-family failures

- **#54002** (`[instsimplify] Incorrect fold of comparison involving unescaped
  malloc`): `malloc` result compared against a value stored in a global via
  `inttoptr`; the optimizer picks "not equal" in one place but not in another
  (an out-of-line helper), so the program can return the wrong result if the
  heap allocator happens to choose the guessed address. The FIXME in
  InstructionSimplify ("This is incorrect, see PR54002 … requires that *all*
  comparisons to that address be false, which InstSimplify cannot guarantee")
  is the malloc analogue of the alloca consistency problem.
- **bz52570 / #51912** ("Invalid codegen when comparing pointer to one past the
  end and then dereferencing that pointer", mentioned in #45725): the
  one-past-the-end adjacency rule (C11 6.5.9p6) vs. LLVM's address model; a
  pointer can be both one-past-the-end of `x` and the address of `y`, so
  replacing all uses of `p` by `x+1` after the comparison is wrong.
- **#43687** (LLVM, integer/memcmp variants, Class A5) and **#13879**
  ("Miscompiled one-past-the-end pointer comparison").
- **bz47090 / #45725 comment 5**: `icmp` of `unnamed_addr` function pointers is
  non-deterministic in the same way; efriedma: "whether two addresses are the
  same or different has to be chosen consistently. This is also why the
  merging transform on `unnamed_addr` is 'one-way'… This is only loosely
  related to the alloca issue."
- **#46103** (`StackColoring mutate IR and generate invalid IR`): stack coloring
  rewrites alloca/bitcast IR after the phase where IR is supposed to be frozen,
  producing invalid IR for Julia; the pass's remapping (RAUW of an alloca with a
  bitcast of another alloca) is a source of extra fragility.
- **#37090** (struct return miscompilation with escaped address) and **#21930**
  ("Comparison between new pointer and stack address not optimized away",
  closed in 2014): the origin of the `noalias`-return-vs-disjoint-storage
  reasoning used for `malloc`/`alloca` comparisons; relevant because it shows
  the intended guarantee is "allocations are disjoint while live", not
  "allocations always compare unequal".
- **#141892** (SimplifyCFG speculated load accesses a dead object): closed as
  fixed by `#157852`'s poison-load rule, but the Alive2 report ("Source is more
  defined than target") documents the UB direction of the same pattern.
- **#167733** (JumpThreading creates PHI arguments for lifetime intrinsics) and
  **#151785** (GVN turns a lifetime operand into a different alloca): after
  `#149310` restricted lifetimes to allocas, ordinary optimizations produced IR
  the verifier rejects; the resolutions are to *drop* or rewrite markers in
  ad-hoc ways (both verified fixed in this checkout). This is the "escaped
  marker" problem in its modern form.
- **Dynamic allocas with `stacksave`/`stackrestore`** (`llvm-bugzilla-archive`
  family; acknowledged in the InstSimplify comment): two marker-free allocas
  in different non-entry blocks can share an address at run time while the
  fold says they are unequal. Verified unchanged in this checkout:
  `reproducers/ir/22-stackrestore-dynamic.ll` (unfolded `lli` exit 1, folded
  exit 0). This is the same class of unsoundness as the lifetime bugs but
  independent of the markers; it shows that "no markers" is not a sufficient
  precondition for a fold either.
- **pgrx#1514** (real-world Rust/PostgreSQL extension, cross-referenced from
  #45725): the crate's bounds-checking assertions for array access were
  affected by the same class of address-value inconsistency, showing the bug
  reaching production library debugging.
- **#87446** ("Clang stack frame is too large"), **#53978** ("Missed
  optimization due to lifetime.end placement"), **#39573** ("Passing struct by
  value instead of const& results in linear stack bloat"), **#47253** ("NPM
  inliner does not perform alloca merging"): the flip side — the current
  mechanism is *needed* for stack size and is already imperfect.

## First-hand verification (this checkout)

To confirm the problem is live in the October 2026 checkout, the following
reproducers were run with the in-tree build (`build/bin/clang`, `build/bin/opt`,
`build/bin/lli`, clang version 24.0.0git, HEAD `8acc97da2192`).

1. **The original #45725 IR.** `opt -passes=instsimplify` on the `@src`
   function still produces, in the `%c == true` block:

   ```llvm
   A:
     call void @f(i1 true)
     call void @f(i1 false)
   ```

   i.e. the two-observation contradiction is unchanged. `opt
   -passes=early-cse` produces the same result (three `f(i1 false)` calls),
   confirming that the miscompile is not tied to one pass.

2. **#43687 (C, `u == v` vs `u - v`).**

   ```c
   unsigned long u, v;
   { int x[5]; u = (unsigned long)x; }
   { int y[5]; v = (unsigned long)y; }
   printf("u=%#lx v=%#lx diff=%#lx eq=%d\n", u, v, u-v, u==v);
   ```

   `clang -std=c11 -O3`: `u=0x7fffffffe4c0 v=0x7fffffffe4c0 diff=0 eq=0`
   (equal values, zero difference, comparison says unequal); `-O0` is
   consistent.

3. **#132085 (StackColoring, `lli`).** The two-1000-byte-allocas example
   with overlapping markers returns

   ```console
   $ lli --stackcoloring-lifetime-start-on-first-use=0 132085.ll ; echo $?
   0
   $ lli --stackcoloring-lifetime-start-on-first-use=1 132085.ll ; echo $?
   1
   ```

   i.e. with the default first-use semantics, two allocations that the markers
   declare simultaneously live are assigned the same address (exit 1 = the
   `icmp eq` says "equal"). The same issue's second reproducer, in which a
   volatile `store i32 42` to one live alloca clobbers another, also still
   reproduces: `lli ...-on-first-use=0` exits 0, `=1` exits 42.

4. **The C11 integer-arithmetic reproducer (A4).** Compiled with `clang -O2`:

   ```console
   x=140737488348360 y=140737488348360 x!=y=1 diff=0 eq=1
   MISCOMPILE
   ```

   where `eq` is a pure-integer predicate (`x-y == y-x && x-y <= -(uintptr_t)1/2`)
   that is true iff `x == y`. One execution observes the same address, a zero
   integer difference, "not equal" under `!=`, and "equal" under integer
   arithmetic. `-O0` is consistent; `-O1` miscompiles in the same way.

5. **The fold is lifetime-blind.** The following function (two allocas with
   fully *overlapping* `lifetime.start`/`end` regions, no escapes) is folded by
   `opt -passes=instsimplify` to `ret i1 false`:

   ```llvm
   %a = alloca i32
   %b = alloca i32
   call void @llvm.lifetime.start.p0(ptr %a)
   call void @llvm.lifetime.start.p0(ptr %b)
   %c = icmp eq ptr %a, %b
   call void @llvm.lifetime.end.p0(ptr %a)
   call void @llvm.lifetime.end.p0(ptr %b)
   ret i1 %c        ; => ret i1 false
   ```

   Folding to `false` here is the *language-correct* outcome (both objects are
   live), but the same code path is used for disjoint lifetimes, where it is
   only correct if storage is never reused. The predicate does not read any
   lifetime information, which is the structural defect: the fold cannot be
   conditioned on the liveness relation even in principle.

These confirm the three core mechanisms (InstSimplify fold, integer
consistency, StackColoring merging) are all still present and observable with
the default optimization pipeline of this checkout.

### Verification battery

`reproducers/run.sh` (with recorded output in `reproducers/golden-run.txt`)
extends the list above to 36 executable assertions covering all classes:
the fold predicate variants (`ir/02`–`08`), marker deletion and dead-path
elimination (`09`, `10`), DSE and load semantics (`11`–`13`), the verifier
(`14`, `15`), StackColoring first-use (`16`–`18`), `byval` and malloc scope
(`19`, `20`), the fixed GVN hoist (`21`), dynamic allocas + stackrestore
(`22`), inliner marker synthesis (`23`), and tmiasko's tag proposal (`24`).
`reproducers/audit.sh` checks 28 structural statements of this dossier
against the sources. Findings from that round that changed the catalogue:
the `memcmp` observation in A5 is consistent now; the #34450 reproducer is
resolved by unrelated loop analysis; #194940/#132952 and #151785/#167733 are
fixed; the LICM store-promotion item (C4) has no live reproducer; and the
stackrestore hole (`ir/22`) plus the inliner's marker multiplicity (`ir/23`)
are additions.

## Class F — Historical (for completeness)

- **#3733** (2009): "Should be possible to share stack slots when variables
  have non-overlapping liveness" — the origin; lattner points at
  `MemoryUseMarkers.txt` as the intended design, i.e. lifetime intrinsics were
  introduced *specifically* to let the backend reuse inlined frame storage.
- **#10493** (2011): memory optimizations were initially blocked by the
  markers; fixed by teaching mem2reg/SROA to look through them. This is the
  first recorded instance of "markers are load-bearing for codegen but
  obstacles for optimization".
- **#16467** (2013): "StackColoring can wrongly merge stack slots: marker
  semantics poorly defined" — the first bug of Class B; shows that the
  marker-visibility holes (GetUnderlyingObjects depth limit) have been known
  for 13 years.
