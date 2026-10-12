; lifetime.start on a live object resets contents to uninitialized per LangRef.
; Predict: the load may be folded to poison/undef; the first store may be
; deleted since no read observes it before the reset.
define i32 @f(i1 %c) {
  %a = alloca i32
  call void @llvm.lifetime.start.p0(ptr %a)
  store i32 7, ptr %a
  call void @llvm.lifetime.start.p0(ptr %a)
  %v = load i32, ptr %a
  ret i32 %v
}
declare void @llvm.lifetime.start.p0(ptr)
