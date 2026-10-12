; The inliner adds lifetime.start/end pairs around inlined allocas that had no
; markers of their own; the region spans the inlined body. Two call sites
; produce two allocas, each with its own pair.
define internal void @callee(ptr %sink, i1 %c) {
entry:
  %x = alloca i32
  store ptr %x, ptr %sink
  br i1 %c, label %a, label %b
a:
  store i32 1, ptr %x
  ret void
b:
  store i32 2, ptr %x
  ret void
}
define void @outer(ptr %sink, i1 %c) {
entry:
  call void @callee(ptr %sink, i1 %c)
  call void @callee(ptr %sink, i1 %c)
  ret void
}
