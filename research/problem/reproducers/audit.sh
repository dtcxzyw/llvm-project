#!/usr/bin/env bash
# Claim audit for the dossier: every structural statement the dossier makes
# about LLVM's implementation is checked against the checkout sources here.
#
# Usage: ./audit.sh [llvm-source-dir]    (default /llvm/llvm)
#
# This fixes the dossier's factual anchors to concrete code locations.  When a
# claim goes stale (the code moves), exactly one check fails and names it.
set -u

SRC="${1:-/llvm}"
PASS=0
FAIL=0

pos() { # pos <name> <fixed-string> <file...>
  local name="$1" pat="$2"; shift 2
  if grep -Fq -- "$pat" "$@"; then PASS=$((PASS+1)); echo "PASS: $name";
  else FAIL=$((FAIL+1)); echo "FAIL: $name (missing '$pat' in $*)"; fi
}
neg() { # neg <name> <fixed-string> <file...>
  local name="$1" pat="$2"; shift 2
  if ! grep -Fq -- "$pat" "$@"; then PASS=$((PASS+1)); echo "PASS: $name";
  else FAIL=$((FAIL+1)); echo "FAIL: $name (unexpected '$pat' in $*)"; fi
}

LR="$SRC/llvm/docs/LangRef.md"
IS="$SRC/llvm/lib/Analysis/InstructionSimplify.cpp"
IC="$SRC/llvm/lib/Transforms/InstCombine/InstCombineCompares.cpp"
SC="$SRC/llvm/lib/CodeGen/StackColoring.cpp"
MI="$SRC/llvm/lib/CodeGen/MachineInstr.cpp"
VF="$SRC/llvm/lib/IR/Verifier.cpp"
DSE="$SRC/llvm/lib/Transforms/Scalar/DeadStoreElimination.cpp"
MCO="$SRC/llvm/lib/Transforms/Scalar/MemCpyOptimizer.cpp"
PMR="$SRC/llvm/lib/Transforms/Utils/PromoteMemoryToRegister.cpp"
CORO="$SRC/llvm/lib/Transforms/Coroutines/CoroFrame.cpp"
MDA="$SRC/llvm/lib/Analysis/MemoryDependenceAnalysis.cpp"
INT="$SRC/llvm/include/llvm/IR/Intrinsics.td"
CGD="$SRC/clang/lib/CodeGen/CGDecl.cpp"

echo "== LangRef =="
pos "alloca zero-size exception" "pointer may not be unique" "$LR"
neg "LangRef has no distinct-alloca-addresses guarantee" "distinct addresses" "$LR"
pos "lifetime.start does not change the address" "does not change the address of the object" "$LR"
pos "icmp compares address bits" "pointers are compared as if they were integers" "$LR"
pos "ptrtoaddr exists" "ptrtoaddr" "$LR"
pos "dead load of stack object returns poison" "returns a poison value instead" "$LR"
pos "icmp/ptrtoint on dead object return a valid result" "return a valid result" "$LR"
pos "captures attribute exists" "Pointer Capture" "$LR"

echo "== Intrinsics / verifier =="
if ! sed -n "/def int_lifetime_start/,/^def /p" "$INT" | grep -q "llvm_i64_ty"; then
  PASS=$((PASS+1)); echo "PASS: lifetime intrinsics have no size argument";
else FAIL=$((FAIL+1)); echo "FAIL: lifetime intrinsics have no size argument"; fi
pos "verifier accepts only alloca/poison" "llvm.lifetime.start/end can only be used on alloca or poison" "$VF"

echo "== InstSimplify (the fold) =="
pos "the 'different addresses for now' comment" "two non-empty allocas have different addresses" "$IS"
pos "fold requires offset-within-size" "Dist.isNonNegative() ? Dist.ult(LHSSize) : (-Dist).ult(RHSSize)" "$IS"
pos "malloc fold FIXME references PR54002" "see PR54002" "$IS"
pos "haveNonOverlappingStorage considers byval args" "isByValArg" "$IS"

echo "== InstCombine (foldAllocaCmp) =="
pos "folding must be consistent" "we need to ensure that this folding is consistent" "$IC"
pos "only single-operand icmps are folded" "The alloca is only used in one icmp operand" "$IC"
pos "capture tracker gates the fold" "PointerMayBeCaptured(Alloca, &Tracker)" "$IC"

echo "== StackColoring =="
pos "first-use default is true" "cl::init(true)" "$SC"
pos "L1-L7 semantics comment" "L7)" "$SC"
pos "returns_twice is treated conservatively" "exposesReturnsTwice" "$SC"
pos "escaped-allocas protection is a hidden option" "protect-from-escaped-allocas" "$SC"
pos "early-machinelicm cannot move markers" "isLifetimeMarker()" "$MI"

echo "== Marker consumers =="
pos "DSE treats lifetime.end as a terminator" "getLocForTerminator" "$DSE"
pos "MemCpyOpt knows about lifetime.start" "Intrinsic::lifetime_start" "$MCO"
pos "PromoteMemToReg inserts store undef" "new StoreInst(UndefValue::get(PromotedType), AI" "$PMR"
pos "CoroFrame keys off lifetime.start" "Intrinsic::lifetime_start" "$CORO"
pos "MDA handles lifetime intrinsics" "lifetime_start" "$MDA"

echo "== Frontend =="
pos "clang suppresses markers for goto-bypassed variables" "PR28267" "$CGD"

echo ""
echo "== audit summary: $PASS checked, $FAIL mismatched =="
exit $((FAIL > 0))
