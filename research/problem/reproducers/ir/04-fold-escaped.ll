; Both allocas escape through an opaque call and are live simultaneously.
; InstSimplify still folds the comparison (haveNonOverlappingStorage does not
; look at escapes); InstCombine's foldAllocaCmp fold would not apply here.
define i1 @f(ptr %sink, ptr %sink2) {
  %a = alloca i32
  %b = alloca i32
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @llvm.lifetime.start.p0(ptr %b)
  store ptr %a, ptr %sink
  store ptr %b, ptr %sink2
  %c = icmp eq ptr %a, %b
  call void @llvm.lifetime.end.p0(ptr %a)
  call void @llvm.lifetime.end.p0(ptr %b)
  ret i1 %c
}
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
