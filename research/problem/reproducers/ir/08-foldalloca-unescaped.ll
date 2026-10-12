; InstCombine's foldAllocaCmp: %a is compared against a function argument and
; has no other uses, so all icmp uses are folded together. In @escaped the
; same comparison survives because the alloca escapes.
define i1 @unescaped(ptr %p) {
  %a = alloca i32
  %c = icmp eq ptr %a, %p
  ret i1 %c
}
define i1 @escaped(ptr %p, ptr %sink) {
  %a = alloca i32
  store ptr %a, ptr %sink
  %c = icmp eq ptr %a, %p
  ret i1 %c
}
