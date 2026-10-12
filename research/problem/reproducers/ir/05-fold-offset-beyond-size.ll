; The InstSimplify fold additionally requires the constant offset distance to
; be less than the object size; at distance 1024 from two 4-byte allocas it
; must not fold (this pins down the exact fold predicate).
define i1 @f() {
  %a = alloca i32
  %b = alloca i32
  %g = getelementptr i8, ptr %b, i64 1024
  %c = icmp eq ptr %a, %g
  ret i1 %c
}
