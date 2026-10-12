# 04 — Constraints and Requirements

This document collects every constraint on a future representation that is
either (a) stated as a requirement in the issue threads, (b) imposed by a
frontend/backend/language that has to keep working, or (c) implied by an
optimization or tool that must not regress. Each item cites its source.

## 4.1 The canonical requirement list

The clearest statement is Eli Friedman's list in #45725 (2023-05-08), which
became the de-facto specification for replacement designs:

> "For local variable allocations, we want to ensure:
> - We can accurately compute the lifetime of each variable.
> - We allow variables with non-overlapping lifetimes to overlap.
> - We forbid variables with overlapping lifetimes from overlapping (or rather,
>   the program behaves as if the lifetimes don't overlap).
> - We can allocate all local variables on entry to the stack frame.
> - Inlining doesn't excessively bloat the stack."

and, listing the defects of the status quo:

> "- The verifier doesn't verify that lifetimes actually make sense.
> - If a variable has multiple lifetimes (when optimizations like inlining
>   clone code), the separate lifetimes have the same provenance and the same
>   address.
> - Understanding the semantics of an alloca requires walking all its uses to
>   find all the associated lifetime intrinsics
> - There's no reasonable way to figure out if two allocations have overlapping
>   lifetimes.
> - There is no way to reliably ensure allocations reuse memory efficiently;
>   coloring is best effort."

The follow-up design sketch (same comment) adds the *interaction* requirements:

> "Once we have that, it should be straightforward to implement the correct
> rule: '`icmp eq`' of with two allocations with overlapping lifetime folds to
> false, and '`icmp eq`' with two allocations with non-overlapping lifetimes
> doesn't fold."

and notes two hard sub-problems: "the allocations have to be properly nested"
(comparable to `llvm.call.preallocated.setup`; free in reverse order) and
"how this interacts with exception handling; probably landing pads need some
sort of annotation".

This list is the backbone of the requirement set. It splits into:

- **R1 (computability)**: lifetime/identity must be derivable from the IR
  alone, without walking all uses, and verifiable.
- **R2 (reuse)**: non-overlapping lifetimes may share storage.
- **R3 (disjointness)**: overlapping lifetimes must not share storage; the
  program behaves as if they don't overlap.
- **R4 (static frame)**: all locals in the function's static frame; no dynamic
  stack growth for normal locals.
- **R5 (inlining)**: stack usage after inlining stays proportional to the
  maximum simultaneous live set, not the sum.
- **R6 (address semantics)**: distinct live allocations compare unequal;
  non-overlapping ones may compare equal or not, but consistently; `icmp` folds
  exactly under the overlapping condition; `ptrtoint` agrees.
- **R7 (optimizer integration)**: alias analysis and the existing
  middle-end/backend optimizations must not regress; storage reuse must be
  reliably computable rather than best-effort coloring.
- **R8 (EH)**: defined interaction with landing pads/unwinding.
- **R9 (compatibility)**: existing IR (bitcode and textual), frontends and
  backends keep working; an upgrade path exists; compile time and optimization
  results are not sacrificed.
- **R10 (operational semantics)**: the model is delivered as an abstract
  machine — step-by-step executable rules for allocation, lifetime
  boundaries, address computation, access and comparison — not only as an IR
  shape. `llubi` is the implementation target and is extended afterwards to
  implement the same rules; its current lack of stack-lifetime and
  address-reuse support (#230810) is a downstream TODO, not a prerequisite
  for the design. Miri and Alive2 are not authoritative references.

## 4.2 Constraints derived from the issue discussions

These are the constraints that emerged from the 2020–2026 threads and are not
all in the list above.

### C1. "No peeking into the future" (stepwise/operational semantics)

nlopes, Discourse t/72697 (2023):

> "when LLVM sees an `alloca`, it must decide whether it's alive or not. To
> conclude that, it must peak in to the future to check if there might be a
> `lifetime.start` on that alloca. If yes, then the alloca is dead, otherwise
> it's alive. Add branching to the equation, and it's nuts. A solution is to
> explicitly mark `alloca`s as dead so there's no guessing."

And Juneyoung Lee's version (Discourse t/57244, 2020):

> "To describe the output state after executing `p = alloca`, the address of
> new alloca should be determined. If observedness is involved, we need to know
> the future state again. We don't know whether the alloca is going to be
> observed or not without seeing the future. This is the problem of the
> current lifetime intrinsics as well."

Consequence: any design that defines semantics in terms of "is this address
observed elsewhere in the program?" must explain how a stepwise/operational
semantics can have that property, or encode the observation in the IR
syntactically.

### C2. Consistency of all observations (`icmp`, `ptrtoint`, integer ops,
bytes)

Ralf Jung, Discourse t/57244 (2020):

> "The program as-written is non-deterministic; x and y have disjoint lifetime
> so they could have the same or a different address. When the compiler decides
> to fold the comparison to false, it means it has to commit to one of the
> possible non-det choices, and needs to stick to that choice. So *just*
> replacing 'xp == yp' by 'false' is incorrect in the sense that the new program
> has a possible behavior that did not occur with the old program: 'true false'
> can now be printed (*if* the allocator chooses to put x and y into the same
> location), whereas the original program would never print 'true false'. […]
> IOW, coalescing 'x' and 'y' in this program is correct, but folding the
> comparison to false is incorrect."

And from jdoerfert, same thread:

> "The interesting part is, lifetimes change. I continue to argue you cannot
> fold if both pointers have escaped. If you do, and other things happen that
> fiddle with the lifetime, you might accidentally coalesce them (explicitly or
> implicitly)."

More precisely, the model must make the following agree at every program point:
`icmp eq` of pointers, `ptrtoint`/`inttoptr` round trips, arithmetic on the
resulting integers, byte-level copies of the address (`memcpy`/`memcmp`), and
address observations through globals or opaque calls (#43687, #107975).
A related trap: alias analysis is *not* a source of equality facts. Ralf Jung,
UCG#390: "aliasing is actually only loosely related to pointer equality. (For
that reason, LLVM cannot use `noalias` to optimize ptr equality tests.)" The
current `IsNoAliasCall`/`isAllocDisjoint` reasoning is about disjoint storage
(sound for accesses) and is only usable for equality because of the "live
allocations are disjoint" language rule.

The sharpest formulation of the consistency requirement is Ralf Jung's
**monotonicity rule** (llvm-dev, 2021-02-08, in the "lifetime.start/end"
thread that is the mailing-list companion of Discourse t/57244):

> "Lifetimes can only change if that does not add new observable behavior. For
> example, if two lifetimes overlap in the original program, then shrinking
> them is not allowed since that would make previously-definitely-inequal
> pointers now be potentially equal."

with the example: `x = malloc(4); y = malloc(4); eq = (x == y); free(x);
free(y); print(eq);` — moving `free(x)` above the `malloc` for `y` is invalid
because it can flip `eq` from defined-false to possibly-true. The same
argument forbids the `stackcoloring-lifetime-start-on-first-use` shrink in
#132085 whenever an address was already observed.

### C3. "Lifetime" must be prescriptive, not merely informational, if it is to
carry the reuse guarantee

Ralf Jung, t/57244:

> "When I write C (or Rust) code, there is no guarantee that different local
> variables have different addresses. And yet when I translate that code to C
> by doing `a = alloca; b = alloca;` […] now I have generated LLVM IR where a
> and b will definitely get different addresses (if alloca works anything like a
> regular allocation operation). This is a correct translation from C to LLVM
> IR, but it heavily restricts the possible allocation choices compared to the
> original C program. […] It is my understanding that this is exactly where the
> lifetime.start and lifetime.end markers come in: they are *prescriptive* […];
> they are how the frontend informs the later stages of the constraints on which
> alloca may overlap and which may not. If the lifetime markers cannot play this
> role, then something else should. There needs to be *some* way for the
> frontend to encode this information."

and the design hint (same thread):

> "The 'proper' way to do this would be to decorate the *alloca* with
> annotations saying for which parts of the function the allocation has to be
> live, and to use that to define which alloca may observably overlap in memory
> and which may not. This would have a rather clear operational semantics. But
> sadly that's not how the lifetime markers have been designed, so the
> syntactic restriction is a way to 'recover' that kind of a design: if each
> lifetime marker can be clearly associated to some alloca, then it's 'as if'
> that marker was just an annotation at the alloca."

### C4. Escaped allocations must remain pair-wise distinct while live (container
semantics)

Juneyoung Lee, t/57244:

> "`p1 = malloc(4); p2 = malloc(4); set<char*> s; s.insert(p1); s.insert(p2);`
> If the second insert did nothing, it would be surprise to programmers […]
> Clearly, IR semantics should guarantee that escaped blocks are disjoint. It
> would be great for verification tools on LLVM IR to be able to answer that
> the second insert will succeed. The problem is that definition of escapedness
> is not clear at the semantic level. […] Stepwisely defining the semantics of
> instructions is a desirable direction IMO."

Also from Rust: `HashMap<*const T>` / `HashSet<*mut T>` must work (thomcc,
rust#107975), and crossbeam-channel and similar code rely on distinct live
locals having distinct addresses (RalfJung reported in the Rust opsem
discussions, UCG#206 / UCG#312).

### C5. Coalescing of escaped allocations is a *feature* and must survive

James Y. Knight's example, t/57244 (and the same example from Ralf, both
unhappy with pointer zapping):

```c
int *p_x, *p_y;
bool test() { { int x = 5; p_x = &x; } { int y = 5; p_y = &y; }
              return p_x == p_y; }
```

> "it ought to be entirely valid to coalesce the variables x and y to a single
> address in the following example, even though the addresses both escape and
> are compared" (jyknight).

So a design that forbids reuse whenever an address escapes fails C5; a design
that requires reuse must nevertheless keep observations consistent (C2).

### C6. "Pointer zapping" must be opt-in (or absent)

Ralf Jung, t/57244:

> "C and C++ have 'pointer zapping', but to my knowledge nothing in the LLVM
> LangRef indicates that LLVM has 'pointer zapping' […] with my Rust hat on, I
> can say that if LLVM would adopt 'pointer zapping', that would be a *serious*
> problem -- it would render safe Rust unsafe, in ways that would be really hard
> to fix without doing a breaking language change. So if LLVM considers making
> use of 'pointer zapping', I think that has to be opt-in from the frontend."

Counter-argument from jdoerfert, same thread: "That argument … has the problem
that it makes our LICM and inliner wrong … if lifetime markers make pointers
'invalid' we cannot hoist uses across them, which we do." Any zapping must
therefore be expressible in a way that movement of address computations (GEPs)
across markers remains legal (see also efriedma in t/78451: "lifetime.start/end
don't block hoisting of references to the address, only accesses to the
underlying memory").

**Decided (project): absent.** The end of a live range invalidates access
only; address computation on the value stays defined under the shared rules,
and no opt-in zapping mechanism is required.

### C7. The verifier must be able to enforce the well-formedness, and passes
must be able to satisfy it

- Michael Kruse, t/44430: asked for verifier-enforced well-formedness;
  candidate rules: `end`/`start` "must (post-)dominate" the matching marker;
  every dynamic path to an `end` passes a `start`.
- rnk, t/44430: the "legal IR" regime means any marker placement that any pass
  produces must be accepted; "poorly specified and need to be replaced".
- The proposed rules are violated in the wild by Polly (conditional start,
  SPEC 444.namd miscompile), by clang itself (`goto` over a scope, #28641), and
  by ASan (`__asan_stack_malloc_N` replaces allocas but keeps markers,
  Juneyoung in t/57244). Discourse t/88931 (2025-11) is a fresh frontend
  confirmation: a producer emitted nested `lifetime.start` for one alloca
  (a pattern introduced by optimizing valid input); there is no reference
  counting, the first `end` takes effect, and the verifier reports nothing.
  The reporter could not "find strict definitions about `lifetime.start/end`
  usage restrictions" — the requirement that passes can satisfy and the
  verifier can enforce does not exist today.
- Clang itself answers #28641 by *suppressing* the markers: a declaration
  bypassed by `goto`/`switch` gets no `lifetime.start` at all (`PR28267`
  comment in `CGDecl.cpp`), which costs the reuse. The same source variable
  can still receive markers in an inlined copy where the bypass has been
  resolved, so inlining changes
  the marker structure of one variable.
- Passes that cannot satisfy a rule must be *compatible* with the new model:
  JumpThreading, GVN, LICM, SROA, MemCpyOpt, ASan, SafeStack, coroutines —
  all currently either drop or rewrite markers (#149310/#150248 era fixes are
  ad-hoc: "drop the marker" / "strip pointer casts").

### C8. Dynamic allocas / `stacksave`/`stackrestore` and non-entry allocas are
out of the static model but must not break

- `haveNonOverlappingStorage`'s comment: a `stackrestore` between two allocas
  means they may have the same address; the "static alloca" notion is
  incomplete because allocas can also appear in non-entry blocks free functions
  (#102823, t/36131: "Allocas not in the entry block are treated as dynamic
  allocas and not stack slots"). This is not a theoretical caveat: two
  marker-free dynamic allocas separated by `stacksave`/`stackrestore` do have
  the same address at run time while InstSimplify folds their comparison to
  false. Any "fold
  only when there are no lifetime markers" rule must therefore also exclude
  `stacksave`/`stackrestore` and non-entry allocas, while still losing the
  measured 7zip-style fold.
- #145801: mixed VLAs and `alloca` miscompile ("early pop of alloca memory").
- `parallel_alloca` RFC (t/90106): the entry-block hoisting convention is
  already unsound for vectorized loops; "instructions don't have identity: they
  can be cloned/merged/etc." (efriedma) — any identity attached to an alloca
  instruction must survive cloning.

**Decided (project): not part of the new model.** Dynamic allocas (non-entry
allocas, VLAs, `stacksave`/`stackrestore`) keep their current semantics; the
new model must not contradict them (compatibility only).

### C9. EH, coroutines, and unwinding

- EH: `lifetime.end` placement relative to `invoke`/landing pads; "in the worst
  case, if the call to the destructor is deleted and a marker isn't inserted,
  the StackColoring will not be able to merge the stack slots but will still
  generate functionally correct code" (t/40133); efriedma's suggestion in
  #45725: "Haven't thought through how this interacts with exception handling;
  probably landing pads need some sort of annotation."
- Coroutines: frame selection uses `lifetime.end` (#88806, t/78451) and
  requires address stability across disjoint lifetime ranges of the same
  alloca (Chuanqi Xu: "the address of a variable should be the same with
  different lifetimes"); `CoroEarly`/`CoroSplit` currently drop markers rather
  than model them correctly (#149310). A replacement must specify whether
  address stability across ranges is guaranteed (the current LangRef says the
  address does not change on a second `lifetime.start`; Alive2 agrees; Miri
  disagrees).
- `setjmp`/`longjmp`: `returns_twice` call sites force conservative treatment
  (#196468, #196542).

**Decided (project): coroutine interaction is required** — a live range that
spans a suspend point keeps its value and address; `setjmp`/`returns_twice`
may be handled conservatively.

### C10. Sanitizers

- ASan use-after-scope and HWASan/memtag stack poisoning are implemented by
  treating `lifetime.start`/`end` (and allocas) as poison/unpoison boundaries;
  the tooling requires *all* markers of an alloca to be analyzable, otherwise
  it gives up (`HasUntracedLifetimeIntrinsic`).
- `#157852` made "load from dead stack object" return `poison` rather than UB;
  a consequence noted in #194940 is that the instrumentation (which traps on
  the load) is not derivable from the specification: a poison load that is
  never used is not UB, so trapping is an extra (implementation) convention.
  Any new design must keep some way to describe these poison regions
  (StackColoring's current model is compatible, per nikic's commit message).
- MSan and MemoryTaggingSupport rely on the same marker-to-region mapping.

### C11. Frontend/language constraints

- **C**: jumping into a scope over its initialization is legal (6.2.4,
  #28641) and computed `goto` cannot always be given markers; C23 6.2.4p8 says
  objects with temporary lifetime "may not have a unique address". C11/C17
  6.2.4p2: a pointer value "becomes indeterminate when the object it points to
  (or just past) reaches the end of its lifetime"; C23 makes using such a
  pointer after the object's lifetime ends *explicitly* UB. Footnote 33: the
  object "has a constant address" during its lifetime — hence comparing two
  *live* objects must reflect distinct addresses, and comparing a dead pointer
  has no defined answer in C.
- **C++**: the C++20 rule (pointers to dead storage are "invalid pointer
  values"; indirection UB; "any other use has implementation-defined
  behavior") was *replaced* by **CWG 2822 "Side-effect-free pointer zap"**
  (accepted as a DR in March 2024): a pointer is "valid in the context of an
  evaluation E" if it points to/into an object whose storage duration has not
  ended at E; indirection through an invalid pointer is UB; boolean
  conversion, additive, relational and equality operations on an invalid
  pointer are *implementation-defined* and produce the pointer's value
  representation. WG21 is moving toward "prospective pointer values" for
  atomic/volatile accesses on invalid pointers (P2414R10, reported into
  C++29) and a hashable bit-representation class (P3347R4, P3790R1's
  `ptr_bits<T>` whose hash is consistent with `<=>`). This matters because it
  shows the standards direction is *away* from non-deterministic comparison
  and toward "the bits are stable, equality is address-based for live
  objects". Also: `sret` arguments are not always `nocapture` (NRVO,
  linkonce_odr), which is why the unescaped-alloca fold cannot be replaced by
  inference (nikic in rust#107975); the C-side allocated-storage rule
  (7.22.3p1 "disjoint from any other object") and C++ [intro.object]/9
  ("distinct addresses and occupy disjoint bytes of storage", modulo the
  as-if footnote for unobservable cases) are the sources of the
  "live objects are distinct" requirement.
- **WG14 TS 6010** (N2676, "A Provenance-aware Memory Object Model for C";
  the pointer-zap papers are N2369/N2443, with WG21 counterpart P1726R5):
  proposes a storage-instance model with `kill` (lifetime end), provenance,
  and abstract addresses that are unique/constant during a lifetime; the
  normative text requires equality operands to be valid, while the
  model annex permits liveness-independent equality — an internal
  contradiction in the current draft (see the language digest). This is the
  closest C standards work to the problem.
- **Rust**: safe code may compare dangling pointers and must get a consistent
  answer; std docs state comparison ignores provenance and addresses are
  integers ("there is always a coherent answer, even if the pointers are
  dangling or from different provenances"); `ptr::eq` and address-keyed
  hashing are defined. MIR `StorageLive`/`StorageDead` semantics (since PR
  #126154): `StorageLive` on a live local is equivalent to
  `StorageDead; StorageLive` ("refresh"; address may change), `StorageDead` on
  a dead local is allowed, returning with live locals is allowed; the rustc
  implementation is currently the *de facto* spec and has known gaps
  (rust#158231: MIR passes break the invariant). `StorageRefresh` (recycling
  storage after a move, rust#61849) is wanted but not implemented. Locals are
  not guaranteed to live on the stack (UCG#312, "resolved in the negative" in
  2023: "We expect to not make this guarantee as it precludes a lot of
  important optimizations") but *are* guaranteed distinct addresses while
  live if non-zero-sized (UCG#206). Address stability across two live periods
  of one local is *not* guaranteed (UCG#15 still open).
- **Julia**: GC frame liveness is modeled with allocas; stack coloring must
  not merge live allocas or GC roots break (JuliaLang/julia#62369).
- **Swift/ObjC**: ARC lifetimes and cleanup code rely on the same intrinsics
  (see clang tests `temporary-lifetime*.cpp`, `stack-reuse-exceptions.cpp`
  touched by `#150248`).

### C12. Compatibility and upgrade path

- Existing bitcode contains `llvm.lifetime.start(i64 N, ptr %p)` (with the
  size operand) and lifetime markers on non-allocas; the upgrade path must
  handle both (`AutoUpgrade.cpp` already drops/retargets markers for the
  `#149310`/`#150248` changes; the 2025/2026 releases broke bitcode build
  compatibility and required fixes, see #153917, #185646).
- Textual IR in tests and out-of-tree frontends is widespread; the durability
  requirement in AGENTS.md says clean breaking changes are acceptable during
  rapid iteration but an upgrade path for existing IR/frontends/backends is a
  hard budget item.
- `structured.alloca` (#186811) was merged with lifetime intrinsics explicitly
  allowed on it ("one question I have here is: What about lifetime intrinsics?
  … Supporting this will be a bit annoying, but probably unavoidable", nikic),
  so the new representation has to interact with a *second* allocation
  instruction that has opaque physical layout.

**Decided (project):** `structured.alloca`, `parallel_alloca` and MLIR
`alloca_scope` must coexist with the new model under defined interaction
rules (the upgrade path is a hard budget item).

### C13. No new compile-time or optimization regressions

- Measured evidence for the optimizer side: nikic's llvm-test-suite
  regression when removing the disjoint-alloca fold (`7zip/MyString.h`,
  rust#107975); the benchmark and compile-time work on the `#131927` empty-pair
  fix (<https://github.com/dtcxzyw/llvm-opt-benchmark/pull/2778>);
  Ralender's new StackColoring prototype (#143800: exec time 0%, compile time
  0%, code size −0.1%, stack space −1.4%) shows the bar expected for backend
  changes.
- Measured evidence for the stack-size side: Julia's 46–67% frame reduction
  from opt-in first-use semantics (JuliaLang/julia#62369); "disabling inliner
  alloca merging cost only +0.02% stack on the test-suite *because* lifetime
  markers took over" (t/41975); GCC's `-fstack-reuse` behavior as the
  cross-compiler baseline (#43598, #109204).

### C14. Stack and heap must not diverge more than the model intends

- hanna-kruppe (Rust Internals 5399, 2017): "the reason why stack and heap
  memory should be the same in this regard is that all memory should be
  interchangeable … I want to choose how I allocate memory … not by language
  lawyering about UB."
- Ralf Jung: "my personal view of the stack is that it's just an optimization:
  Really, we could allocate every local variable on the heap individually …
  doing this with a stack discipline is just a lot more efficient."
- **Decided (project): fully aligned.** After allocation, a stack object is
  indistinguishable from a heap object (same provenance, access, capture and
  comparison rules); only the allocation mechanism — static frame, reuse
  between dead ranges — is alloca-specific. The 2026 Allocator Provenance
  Model (t/91106) makes address identity an explicit `allockind` property for
  heap, and the stack side must fit that framework rather than inventing a
  different rule.
- Practical consequences: heap-to-stack transformations (Attributor) and
  stack-to-heap transformations (alloca lowering on platforms without a
  stack, Sanjoy Das t/52381) must remain legal, and the "escaping" rules for
  both must match.

### C15. Provenance over a local's live ranges

The pointer/provenance rules shared with heap (capture rules, `ptrtoint` /
`inttoptr`, `icmp` addressing) are out of scope here; they follow the shared
model. The alloca-specific requirements are:

- **One live range per value**: each live range of a local is introduced as a
  fresh SSA value with fresh provenance; the representation has no `alloca`
  that carries several live ranges. Storage reuse between dead ranges does
  not merge identity.
- **Validity ends with the range**: a range's value stops granting access at
  its end; address computation on it (`gep`/`ptrtoint`/`ptrtoaddr`/`icmp`)
  stays defined, loads return poison, stores are UB. There is no address-level
  zapping (C6).
- **A new range is a new value**: opening a live range yields a new value and
  must not require rewriting existing pointer values in place (SSA), so that
  address computations may be hoisted across boundaries.
- **Exposure is bound to the range**: an address exposed via `ptrtoint` is not
  usable through `inttoptr` to access the object after the range ends, nor to
  access a later range that reuses the address.
- **`icmp` stays provenance-free**: provenance never justifies an
  `icmp`/`ptrtoint` fold; equality and its consistency regime are the
  address-level requirements (R3, R6).

`llubi` does not implement this live-range closure yet (#230810); that is a
downstream TODO tracked by R10, not a prerequisite for defining the rules.

## 4.3 Constraints implied by "expected solution must express X"

In terms of Verifiable-IR / semantics terminology (used by verifier and
transformation design):

1. **Identity must be a syntactically visible property** of the allocation
   instruction/result (or of a lifetime token value), not inferred from
   observation sites (C1, R1).
2. **Liveness must be a property of the program's control flow**, not of the
   dynamic execution history in a way that cannot be bounded; otherwise
   violations cannot be diagnosed (C4: "definition of escapedness is not clear
   at the semantic level"; C1).
3. **All observations that depend on identity must be retrievable in one
   place** — the current model requires walking uses and resolving pointers
   (R1; Efriedma's requirement #3).
4. **Reuse decisions must be stable under optimization**: if a pass derives
   "may share storage" and another pass later relies on it (or on the contrary
   on distinct addresses), the two must not be able to disagree (R6, C2; see
   the C/D classes in `03`).
5. **Movement of address computations across (de)allocation points must stay
   legal** wherever it is today (C6, C9 coroutines), while movement of memory
   accesses outside a live region must have well-defined consequences
   (currently: load → poison, store → UB; `#157852`).
6. **The representation must be lowerable to a static frame on entry** (R4),
   which in practice means the address/identity information has to be
   translateable to machine stack slot assignment plus, if needed, code in the
   prologue (no run-time stack growth for normal locals).
7. **Every frontend pattern must map onto the representation**: scope-based
   locals (C/C++/Rust blocks), temporaries and temporaries bound to
   references (C++), `goto`/EH-unwinding early exits, coroutine frames,
   `byval`/`sret` ABI copies, GC frames, `alloca`-scopes in MLIR, and
   `structured.alloca` (C11, C12).
8. **The result must itself be an operational semantics** (R10): stepwise
   rules that can be executed, so that `llubi` can implement and check them;
   this is the primary acceptance criterion. The current model fails this
   (Alive2 and Miri disagree with the backend and with each other; ASan gives
   up; llubi cannot judge stack lifetimes or address reuse, see `#230810`).
