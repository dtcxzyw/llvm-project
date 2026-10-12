; Same two addresses observed both as pointers and as integers. The integer
; results are stored and reloaded so that InstSimplify cannot convert the
; integer comparison back into a pointer comparison; the pointer comparison is
; still folded to false, while the integer comparison must stay.
@ga = global i64 0
@gp = global i1 0

define {i1, i1} @f() {
  %a = alloca [2 x i32]
  %b = alloca [2 x i32]
  %ia = ptrtoint ptr %a to i64
  %ib = ptrtoint ptr %b to i64
  store i64 %ia, ptr @ga
  store i64 %ib, ptr @gp
  %la = load i64, ptr @ga
  %lb = load i64, ptr @gp
  %ieq = icmp eq i64 %la, %lb
  %peq = icmp eq ptr %a, %b
  %r0 = insertvalue {i1, i1} poison, i1 %peq, 0
  %r1 = insertvalue {i1, i1} %r0, i1 %ieq, 1
  ret {i1, i1} %r1
}
