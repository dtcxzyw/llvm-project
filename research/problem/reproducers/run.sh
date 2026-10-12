#!/usr/bin/env bash
# Reproducer suite for the alloca / llvm.lifetime semantics dossier.
#
# Usage:  ./run.sh [llvm-build-dir]      (default: /llvm/build)
#
# Each case asserts one property of the current semantics.  Failures are
# counted; a summary with observations is printed at the end.  The assertions
# are what this dossier claims about LLVM as of the checkout date; a future
# change in any pass makes the corresponding case fail.
set -u

BUILD="${1:-/llvm/build}"
CLANG="$BUILD/bin/clang"
OPT="$BUILD/bin/opt"
LLC="$BUILD/bin/llc"
LLI="$BUILD/bin/lli"

HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
NOTES=()

say()  { printf '%s\n' "$*"; }
ok()   { PASS=$((PASS + 1)); say "PASS: $1"; }
bad()  { FAIL=$((FAIL + 1)); say "FAIL: $1"; }
note() { NOTES+=("$1"); say "NOTE: $1"; }

# expect_bash <name> <bash-script>   -- pass iff the script exits 0
expect_bash() {
  local name="$1" script="$2"
  if bash -c "$script" >"$TMP/out.$$" 2>&1; then
    ok "$name"
  else
    bad "$name"
    sed -n '1,40p' "$TMP/out.$$" | sed 's/^/    | /'
  fi
}

# expect_exit <name> <code> <command...>
expect_exit() {
  local name="$1" code="$2"; shift 2
  "$@" >"$TMP/out.$$" 2>&1
  local got=$?
  if [ "$got" = "$code" ]; then
    ok "$name (exit $got)"
  else
    bad "$name (expected exit $code, got $got)"
    sed -n '1,40p' "$TMP/out.$$" | sed 's/^/    | /'
  fi
}

IR="$HERE/ir"
C="$HERE/c"
CPP="$HERE/cpp"

say "== tools: $("$OPT" --version | head -1) =="

# ------------------------------------------------------------------ the folds
# 01: #45725: the direct comparison in block A is folded while the call to
# @compare is not; f is called with two different values from one execution.
expect_bash "01 two observations disagree in block A" \
  "$OPT -passes=instsimplify -S $IR/01-45725-two-observations.ll \
   | sed -n '/^A:/,/^B:/p' > $TMP/a.txt; \
   test \"\$(grep -c 'call void @f(i1 true)' $TMP/a.txt)\" = 1 && \
   test \"\$(grep -c 'call void @f(i1 false)' $TMP/a.txt)\" = 1 && \
   ! grep -q 'f(i1 %c2)' $TMP/a.txt"

# 02/03: identical fold with overlapping and with disjoint lifetimes.
expect_bash "02 fold with overlapping lifetimes" \
  "$OPT -passes=instsimplify -S $IR/02-fold-blind-overlap.ll | grep -q 'ret i1 false'"
expect_bash "03 fold with disjoint lifetimes" \
  "$OPT -passes=instsimplify -S $IR/03-fold-blind-disjoint.ll | grep -q 'ret i1 false'"

# 04: escapes do not disable the InstSimplify fold.
expect_bash "04 fold despite escape" \
  "$OPT -passes=instsimplify -S $IR/04-fold-escaped.ll | grep -q 'ret i1 false'"

# 05/06: known non-zero size and offset-within-size are required to fold.
expect_bash "05 no fold beyond object size" \
  "! $OPT -passes=instsimplify -S $IR/05-fold-offset-beyond-size.ll | grep -q 'ret i1 false'"
expect_bash "06 no fold for zero-size allocas" \
  "! $OPT -passes=instsimplify -S $IR/06-zero-size.ll | grep -q 'ret i1 false'"

# 07: pointer comparison folds while the integer comparison on the same two
# addresses stays.
expect_bash "07 pointer cmp folded, integer cmp kept" \
  "$OPT -passes=instsimplify -S $IR/07-ptrtoint-vs-icmp.ll > $TMP/07.ll; \
   grep -q 'i1 false, i1 poison' $TMP/07.ll && \
   grep -q '%ieq = icmp eq i64 %la, %lb' $TMP/07.ll"

# 08: InstCombine's foldAllocaCmp folds only the unescaped comparison.
expect_bash "08a unescaped alloca cmp folded" \
  "$OPT -passes=instcombine -S $IR/08-foldalloca-unescaped.ll \
   | sed -n '/@unescaped/,/^}/p' | grep -q 'ret i1 false'"
expect_bash "08b escaped alloca cmp kept" \
  "$OPT -passes=instcombine -S $IR/08-foldalloca-unescaped.ll \
   | sed -n '/@escaped/,/^}/p' | grep -q 'icmp eq ptr %a, %p'"

# ------------------------------------------------------------------ markers
# 09: InstCombine deletes the empty overlapping prefix pair (#131927).
expect_bash "09 empty lifetime pairs removed" \
  "test \"\$($OPT -passes=instcombine -S $IR/09-empty-pair-removal-131927.ll \
     | grep -c 'call void @llvm.lifetime.start')\" = 2"

# 10: #169361: the assume makes the overlapping path dead; simplifycfg deletes
# it, after which the lifetimes no longer overlap.
expect_bash "10 assumed-away overlap path is deleted" \
  "! $OPT -passes='instsimplify,instcombine,simplifycfg' -S $IR/10-assume-dead-path-169361.ll \
     | grep -q '^bb1:'"

# 11: the load from a dead alloca stays a load (no real value is read; the
# semantics is "returns poison", which is what makes the non-fold legal).
expect_bash "11 load after end is not replaced by a value" \
  "$OPT -passes=instsimplify -S $IR/11-load-after-end.ll | grep -q 'load i32, ptr %a'"

# 12: DSE kills stores before lifetime.end.
expect_bash "12 stores before end are dead" \
  "test \"\$($OPT -passes=dse -S $IR/12-store-before-end-dse.ll | grep -c 'store i32')\" = 0"

# 13: lifetime.start resets contents: the store before the second start dies.
expect_bash "13 store before second start is dead" \
  "test \"\$($OPT -passes=dse -S $IR/13-start-resets-contents.ll | grep -c 'store i32')\" = 0"

# 14: verifier accepts meaningless marker configurations.
expect_exit "14 verifier accepts unbalanced markers" 0 \
  "$OPT" -passes=verify -S "$IR/14-verifier-unbalanced-markers.ll"
# 15: verifier rejects a non-alloca marker operand (PHI/select).
expect_exit "15 verifier rejects select operand" 1 \
  "$OPT" -passes=verify -S "$IR/15-verifier-phi-marker.ll"

# --------------------------------------------------------------- StackColoring
expect_exit "16 overlapping lifetimes share a slot (exit 1)" 1 \
  "$LLI" "$IR/16-stackcoloring-overlap-132085.ll"
expect_exit "16b with first-use=0 they stay distinct (exit 0)" 0 \
  "$LLI" --stackcoloring-lifetime-start-on-first-use=0 "$IR/16-stackcoloring-overlap-132085.ll"
expect_exit "17 store to live %b clobbers live %a (exit 42)" 42 \
  "$LLI" "$IR/17-stackcoloring-clobber-132085.ll"
expect_exit "17b with first-use=0 no clobber (exit 0)" 0 \
  "$LLI" --stackcoloring-lifetime-start-on-first-use=0 "$IR/17-stackcoloring-clobber-132085.ll"
expect_bash "18 marker-only-start allocas are reused (fi#1 dead)" \
  "$LLC -print-after=stack-coloring $IR/18-marker-only-start.ll 2>&1 | grep -q 'fi#1: dead'"

# --------------------------------------------------------- other allocations
expect_bash "19 byval arg vs alloca folds" \
  "$OPT -passes=instsimplify -S $IR/19-byval-vs-alloca.ll | grep -q 'ret i1 false'"
expect_bash "20a isolated malloc guess folds" \
  "$OPT -passes=instsimplify -S $IR/20-malloc-guess-54002.ll \
   | sed -n '/@fold_isolated/,/^}/p' | grep -q 'ret i1 false'"
expect_bash "20b captured malloc pointer does not fold" \
  "$OPT -passes='instsimplify,instcombine' -S $IR/20-malloc-guess-54002.ll > $TMP/20.ll; \
   sed -n '/@test/,/^}/p' $TMP/20.ll | grep -q 'icmp'"

# 21: GVN must not hoist a load above its own lifetime.start (#194940 fix).
expect_bash "21 GVN does not hoist a load above lifetime.start" \
  "! $OPT -passes=gvn -S $IR/21-gvn-hoist-194940.ll \
     | sed -n '/^cold:/,/^merge:/p' | grep -q 'load'"

# 22: dynamic allocas + stackrestore: unsound without any lifetime markers.
expect_exit "22 stackrestore: addresses are equal at run time (exit 1)" 1 \
  "$LLI" "$IR/22-stackrestore-dynamic.ll"
expect_exit "22b folded program exits 0" 0 \
  bash -c "$OPT -passes=instsimplify -o $TMP/22.ll -S $IR/22-stackrestore-dynamic.ll && $LLI $TMP/22.ll"

# 23: the inliner adds marker pairs around inlined no-marker allocas.
expect_bash "23 inliner adds one start and one end per exit" \
  "$OPT -passes=inline -S $IR/23-inliner-adds-markers.ll > $TMP/23.ll; \
   test \"\$(grep -c 'call void @llvm.lifetime.start' $TMP/23.ll)\" = 2 && \
   test \"\$(grep -c 'call void @llvm.lifetime.end' $TMP/23.ll)\" = 4"

# 24: tmiasko's tag proposal: baseline merges, tags prevent the merge (via the
# degenerate-slot path), and one InstCombine run deletes the tags again.
expect_bash "24a tag proposal: baseline slots merge" \
  "$LLC -print-after=stack-coloring $IR/24a-tag-proposal-baseline.ll 2>&1 | grep -q 'fi#1: dead'"
expect_bash "24b tag proposal: inserted tags prevent the merge" \
  "! $LLC -print-after=stack-coloring $IR/24-tag-proposal-131927.ll 2>&1 | grep -q 'fi#1: dead'"
expect_bash "24c InstCombine deletes the inserted tags" \
  "$OPT -passes=instcombine -S $IR/24-tag-proposal-131927.ll > $TMP/24.ll; \
   test \"\$(grep -c 'call void @llvm.lifetime.start' $TMP/24.ll)\" = 2 && \
   test \"\$(grep -c 'call void @llvm.lifetime.end' $TMP/24.ll)\" = 2"

# 25: marker-free allocas are never reused (L1).
expect_bash "25 marker-free allocas are never merged" \
  "! $LLC -print-after=stack-coloring $IR/25-marker-free-no-merge.ll 2>&1 | grep -qE 'fi#[0-9]+: dead'" 

# ------------------------------------------------------------------ C level
expect_bash "C-A3 equal addresses, comparison folded to 0" \
  "$CLANG -O2 -o $TMP/a3 $C/a3-scoped-locals.c 2>/dev/null && $TMP/a3 | grep -q 'eq=0 diff=0'"

# A4: the integer-level contradiction. main() returns 1 when it observes
# p.x != p.y although the two integers satisfy the equality predicate.
expect_bash "C-A4 contradiction observed at -O2" \
  "$CLANG -O2 -o $TMP/a4 $C/a4-integer-consistency.c 2>/dev/null && ! $TMP/a4"
expect_bash "C-A4 -O0 is consistent" \
  "$CLANG -O0 -o $TMP/a4o $C/a4-integer-consistency.c 2>/dev/null && $TMP/a4o"

$CLANG -O2 -o "$TMP/a5" "$C/a5-memcmp.c" 2>/dev/null
note "C-A5 memcmp output: $("$TMP/a5" 2>/dev/null)"

# D1: clang suppresses markers for variables bypassed by goto (PR28267), so
# @f has no markers; the inlined copy in @main (where the bypass is gone with
# the constant condition) does get a start/end pair. Inlining thus changes the
# lifetime structure of the same source variable.
expect_bash "C-goto: f has no markers, inlined main copy does" \
  "$CLANG -O1 -S -emit-llvm -o $TMP/goto.ll $C/goto-over-scope.c && \
   test \"\$(sed -n '/@f(/,/^}/p' $TMP/goto.ll | grep -c 'lifetime.start')\" = 0 && \
   sed -n '/@main(/,/^}/p' $TMP/goto.ll | grep -q 'lifetime.start' && \
   sed -n '/@main(/,/^}/p' $TMP/goto.ll | grep -q 'lifetime.end'"

# ------------------------------------------------------------------ C++ level
$CLANG -O2 -S -emit-llvm -o "$TMP/self.ll" "$CPP/self-assignment.cpp" 2>/dev/null
if grep -q 'icmp eq ptr' "$TMP/self.ll"; then
  note "C++ self-assignment: pointer comparison survived"
else
  note "C++ self-assignment: pointer comparison folded away"
fi

# The real 7zip shape: both allocas escaped AND marked, yet the check is gone.
expect_bash "C++ escaped+marked self-assignment check is folded" \
  "$CLANG -O2 -S -emit-llvm -o $TMP/selfesc.ll $CPP/self-assignment-escaped.cpp && \
   sed -n '/both_escaped/,/^}/p' $TMP/selfesc.ll > $TMP/selfesc_body.ll && \
   grep -q 'llvm.lifetime.start' $TMP/selfesc_body.ll && \
   ! grep -q 'icmp eq ptr' $TMP/selfesc_body.ll"

expect_bash "C++ temporaries: 32 KiB frame without markers" \
  "$CLANG -O2 -S -o $TMP/temp.s $CPP/temporaries.cpp 2>/dev/null && \
   grep -qE 'subq[[:space:]]+\\\$32768, %rsp' $TMP/temp.s && \
   $CLANG -O2 -S -emit-llvm -o $TMP/temp.ll $CPP/temporaries.cpp && \
   ! grep -q 'lifetime.start' $TMP/temp.ll"

say ""
say "== summary: $PASS passed, $FAIL failed =="
for n in "${NOTES[@]:-}"; do [ -n "$n" ] && say "  note: $n"; done
exit $((FAIL > 0))
