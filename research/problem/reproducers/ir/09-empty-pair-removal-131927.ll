; #131927: the overlapping prefix pairs are "empty" (start immediately
; followed by end) and are removed by InstCombine. Removing them turns the
; only overlapping part of the lifetimes into disjoint lifetimes, which
; changes which addresses may be reused.
define { i1, i1 } @f() {
  %a = alloca ptr
  %b = alloca ptr
  ; Overlapping lifetimes (removed by InstCombine)
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @llvm.lifetime.start.p0(ptr %b)
  call void @llvm.lifetime.end.p0(ptr %a)
  call void @llvm.lifetime.end.p0(ptr %b)
  ; Disjoint lifetimes
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @g(ptr %a)
  call void @llvm.lifetime.end.p0(ptr %a)
  call void @llvm.lifetime.start.p0(ptr %b)
  call void @g(ptr %b)
  call void @llvm.lifetime.end.p0(ptr %b)
  ; Obscured equality comparison (see #45725 for the direct fold).
  %1 = icmp ule ptr %a, %b
  %2 = icmp uge ptr %a, %b
  %3 = insertvalue { i1, i1 } poison, i1 %1, 0
  %4 = insertvalue { i1, i1 } %3, i1 %2, 1
  ret { i1, i1 } %4
}
declare void @g(ptr)
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
