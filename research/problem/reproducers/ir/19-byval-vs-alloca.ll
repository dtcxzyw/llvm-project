; byval arguments are modeled as storage disjoint from allocas and globals;
; the comparison folds even though both pointers are "live".
define i1 @f(ptr byval(i32) %arg, ptr %g) {
  %a = alloca i32
  %c1 = icmp eq ptr %arg, %a
  %c2 = icmp eq ptr %arg, %g
  %c = and i1 %c1, %c2
  ret i1 %c
}
