# 05 — Optimizations, Passes, and Frontends

## 5.1 Memory effects of the two instructions

`frame.local` and `frame.end` are **instructions**, not calls; there is no
intrinsic attribute surface to teach and no `assume`-style declaration whose
position matters.

| Instruction | Bytes | Value state |
| --- | --- | --- |
| `frame.local` / `renew` | **writes (resets) its extent to `undef`** | creates the instance token |
| `frame.end` | no byte change | kills the token; accesses through it become poison/UB |

Semantics for analyses:

- `frame.local` is a **def of its whole extent** (like a `store undef`); stores
  before it are dead; loads cannot be forwarded across it.
- `frame.end` has no memory effect. A load/store moved *before* it is a
  refinement (more defined); moved *after* it through the same handle becomes
  poison/UB, i.e. a pass must not turn a defined access into an undefined one.
- Address computation is unaffected by both.

## 5.2 Alias analysis

For **defined (in-bounds) accesses** (both through live tokens):

- **Different roots: NoAlias.** Suppose both accesses are defined, so both
  instances are live at their accesses. If the accesses could conflict (same
  bytes, program-order dependence), the two roots would be simultaneously live
  at some point → `Overlap` → M1 separates them in every placement → the
  addresses differ. Co-located roots only occur for `¬Overlap` roots, and then
  the reset rule (L3) makes cross-root value flow impossible. So NoAlias is
  sound and matches today's `alloca` behavior.
- **Same root (including `renew` chains): MayAlias**; ordinary dependence
  analysis in the root's extent.
- **Foreign storage**: the shared model.

`distinct` sites are NoAlias against everything (they are disjoint from all
sites in every placement); this is the same answer the same-root/different-root
rule already gives for other sites, but `distinct` also excludes foreign
storage classes.

This deletes the entire "teach MemoryLocation/DSE/GVN about a call intrinsic"
port: the AA answers come from the site relation (`Overlap`) plus L3, both
already implemented for the layout/certificate.

## 5.3 Specific passes

- **mem2reg / SROA / LogicalSROA**: sites replace allocas. Promotion deletes
  the site and its scopes (with the usual address-observation precondition for
  observable identity changes); splits produce new sites with fresh scopes;
  pieces never share one site. A site with no uses at all may be deleted by the
  dedicated cleanup: its resets cannot be observed (no access exists), so the
  removal is unobservable; generic DCE must keep it while any use remains
  because the reset is a write.
- **DSE**: a store through a root is dead as soon as no load through the *same
  root* can read it before the scope ends — cross-root reads are
  reset-separated (L3), so their presence does not keep it alive. Stores before
  an opener are dead (the opener resets).
- **GVN/NewGVN**: the opener is a def of its extent; loads after it cannot be
  forwarded from before; same-root value flow is ordinary. No special "reset
  means undef" hook beyond the store semantics.
- **MemorySSA**: the opener is a `MemoryDef` of the site's extent (a
  `MemoryLocation` derived from the instruction itself, not from an operand);
  `frame.end` creates no access. Walkers stop at the opener for aliasing
  locations; the layout/`Overlap` relation supplies NoAlias between roots.
- **LICM / loop transforms**: an opener inside a loop is a def in the loop; a
  store cannot leave a scope (UB). **Cloning or duplicating a site changes its
  identity**, so an unrolled/versioned copy must preserve address relations:
  keep one site with ends per clone, or hoist a root and use `renew` per clone
  (same address), unless the site is address-unobserved (`02` §2.4.6).
  Re-entry is verifier-checked, so clones must come with ends.
- **MemCpyOpt**: extension is always sound; shrinking requires the unobserved
  precondition; call-slot rewrites pass handles; the result of an elimination
  that needs a lifetime at a call site uses `renew`.
- **Inliner**: `02` §2.4.5 (scope extension), `03` §3.3.1 (the edits).
- **CodeExtractor / HotColdSplit / outlining**: extracted sites are new sites
  in the new function; handles passed across the boundary are foreign
  arguments; the transformation *adds* M3 facts, so it is a refinement (L6).
- **CoroSplit**: an object whose address lives across a suspend moves to the
  coroutine frame and leaves the stack model: it becomes a heap-like allocation
  with allocation-disjointness; its scopes are rebuilt where opener and
  accesses land in one split function (with valid ends), otherwise dropped and
  the handle is the address carrier. The splitter must not leave a scope that
  spans two split functions.
- **ASan / HWASan / MSan / MTE**: the scope extent is the poison/unpoison
  region; the site is the `frame.local`; instrumentation brackets opener/end.
- **SelectionDAG / GlobalISel**: sites become frame indices; scope
  instructions emit no code (except sanitizer brackets); the layout replaces
  `StackColoring`.

## 5.4 Dynamic allocas and promotion

- Dynamic allocas (`alloca` with runtime size, `stacksave`/`stackrestore`) stay
  in the shared model: no scopes, no `distinct`, disjoint from the static frame
  while live, never merged, never folded (except the permanent cross-class fact
  against frame sites).
- A non-entry, constant-size alloca is *not* a site either: each execution
  allocates fresh storage, so instances have distinct addresses while the old
  C/LLVM semantics holds; a site would give all instances one address.
- A dynamic alloca may be promoted to a site only when **per-instance address
  identity is not observable**: either its address is never observed, or it is
  observed only within one instance's lifetime and no two instances are ever
  compared. Under that condition the promotion:
  1. gives it explicit scopes at each former dynamic-allocation point (the
     former per-execution storage becomes a fresh `frame.local`, or a
     `renew`-style reset per execution if the address must stay stable within a
     scope);
  2. preserves value semantics: without per-execution scopes, prove
     write-before-read (the whole-function scope has no reset).
  If the address can be observed across instances (the common
  "address stored in a container" case), the promotion is **not** allowed and
  the alloca stays dynamic.

## 5.5 Frontends

**What a frontend emits.**

| Construct | Emission |
| --- | --- |
| a local with a scope | one `frame.local` at scope entry, `frame.end` on each exit path |
| a refresh (Rust `StorageLive/Dead` again) | a new site (address may change) or `renew` (address pinned) |
| placement new / union member | `renew` (optionally of a constant GEP) |
| GC roots, absolute allocation identity | `distinct` |
| a local with no scope at all | the upgrade gives it an explicit whole-function scope; frontends can always emit one |

**Range precision is the frontend's responsibility.** A scope is the semantic
fact; the frontend may end it early only where no handle of the site is
observed (no `icmp`/`ptrtoint`/capture/store) until the next opener and the
language imposes no distinctness. The safe default for an address-observed
local is its lexical scope. This is the mirror of the compiler rule that a
scope of an observed site is never shrunk.

**C/C++ (clang/CIR)**: address-taken locals get a site per lexical scope;
full-expressions get sites; `goto`-bypassed declarations get the explicit
whole-object scope; EH cleanups carry the ends; `sret`/NRVO/`byval` are caller
storage (foreign pointers in the callee). C++ placement new and union members
use `renew`.

**Rust**: `StorageLive/Dead` map to sites/ends; refreshes are new sites or
`renew`; `ptr::eq` on live locals is exact by F3; dangling-pointer comparisons
are language-indeterminate and are not folded (F4).

**Julia**: GC-frame liveness is a scope per use region; roots that must not
merge are `distinct`.

**Swift/ObjC**: ARC cleanups are exit paths with ends; temporaries get sites.

**`structured.alloca` / `parallel_alloca`**: a structured object is expressed
as a site (the `frame.local` surface carries the type/alignment; a structured
variant of the site instruction carries the opaque layout). It is never a call
result turned into a site. Interior access stays `structured.gep` and ranges
work at the base or at statically-known offsets; lanes are sites; `distinct`
where identity is required.

## 5.6 Pass port list

Everything that handles `alloca` must understand `frame.local`; everything that
inspects `llvm.lifetime` loses its task (there are no markers). The exhaustive
lifetime-surface inventory compiled for an earlier (intrinsic-based) design
(`work/review/frame-memory-effects.md`, 168 sites / 68 files) remains a map of
*which passes touch stack locals*, but the intrinsic-attribute, marker-pairing
and constraint work listed there does not apply: there is no call intrinsic, no
`frame.separate`, and no access-handle audit.

The classes:

- **instruction plumbing**: verifier, parser/printer, bitcode, `IRBuilder`,
  `Instruction`, `Local.cpp`, `CloneFunction` (clone with operands), `LCSSA`,
  `PredicateInfo`, `SimplifyCFG` (do not delete scope instructions; they are
  not trivially dead while their handle is used);
- **promotion/splitting**: `PromoteMemoryToRegister`, `SROA`, `LogicalSROA`,
  `InstCombine`'s alloca rewrites;
- **memory optimizations**: DSE, GVN/NewGVN, LICM, MemCpyOpt, MSSA builders;
- **motion/cloning**: inliner, loop transforms, JumpThreading, CodeExtractor,
  HotColdSplit, PartialInlining, TRE, LowerMatrixIntrinsics, InferAddressSpaces,
  CodeGenPrepare;
- **frame selection**: `StackColoring` (replaced by the layout), `StackLifetime`
  (replaced by the scope queries), CoroSplit/CoroFrame, SafeStack, ASan/HWASan/
  MSan/MTE, `-fstack-size-section`;
- **frontends/upgrade**: clang, rustc, `frame-upgrade`.

No pass needs a fold emitter, a constraint canonicalizer, or an access-handle
auditor; those obligations do not exist in SL.
