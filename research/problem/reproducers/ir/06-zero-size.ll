; Zero-sized allocas: LangRef says the pointer "may not be unique". The
; object-size based fold must not apply.
define i1 @f() {
  %a = alloca i8, i64 0
  %b = alloca i8, i64 0
  %c = icmp eq ptr %a, %b
  ret i1 %c
}
