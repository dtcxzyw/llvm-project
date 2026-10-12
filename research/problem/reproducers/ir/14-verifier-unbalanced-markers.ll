; The verifier enforces only the operand shape: end without start, markers in
; loops, start inside a branch, and icmp/ptrtoint after end are all accepted.
define i32 @end_without_start() {
  %a = alloca i32
  call void @llvm.lifetime.end.p0(ptr %a)
  ret i32 0
}
define i32 @start_in_loop(i1 %c) {
  %a = alloca i32
  br label %loop
loop:
  call void @llvm.lifetime.start.p0(ptr %a)
  store i32 5, ptr %a
  br i1 %c, label %loop, label %exit
exit:
  ret i32 0
}
define i1 @cmp_after_end() {
  %a = alloca i32
  %b = alloca i32
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @llvm.lifetime.end.p0(ptr %a)
  %c = icmp eq ptr %a, %b
  ret i1 %c
}
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
