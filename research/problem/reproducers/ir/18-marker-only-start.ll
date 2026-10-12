; Julia-style use (#62369): only lifetime.start is emitted, immediately after
; the alloca. StackColoring still uses first-use semantics, so the slot is
; reuseable whenever the uses do not overlap. %c has no markers at all and is
; always in scope.
define i32 @f(i1 %cond, ptr %out) {
entry:
  %a = alloca [64 x i8]
  %b = alloca [64 x i8]
  %c = alloca [64 x i8]
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @llvm.lifetime.start.p0(ptr %b)
  br i1 %cond, label %use_a, label %use_b
use_a:
  store volatile i8 1, ptr %a
  br label %join
use_b:
  store volatile i8 2, ptr %b
  br label %join
join:
  store volatile i8 3, ptr %c
  ret i32 0
}
declare void @llvm.lifetime.start.p0(ptr)
