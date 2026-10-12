; Disjoint lifetimes; identical fold, but here it is only sound if the
; backend never reuses the storage. StackColoring does reuse it.
define i1 @f() {
  %a = alloca i32
  %b = alloca i32
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @llvm.lifetime.end.p0(ptr %a)
  call void @llvm.lifetime.start.p0(ptr %b)
  %c = icmp eq ptr %a, %b
  call void @llvm.lifetime.end.p0(ptr %b)
  ret i1 %c
}
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
