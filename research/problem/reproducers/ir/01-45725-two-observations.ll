; Original #45725 reproducer (Ralf Jung, 2020), modernized to opaque pointers
; and size-less lifetime intrinsics.
; opt -passes=instsimplify: block A must not contain f(true); f(false).
define i1 @compare(ptr %p, ptr %q) {
  %c = icmp eq ptr %p, %q
  ret i1 %c
}
define void @src() {
  %p = alloca i32
  %q = alloca i32
  call void @llvm.lifetime.start.p0(ptr %p)
  call void @llvm.lifetime.end.p0(ptr %p)
  call void @llvm.lifetime.start.p0(ptr %q)
  %c = call i1 @compare(ptr %p, ptr %q)
  br i1 %c, label %A, label %B
A:
  call void @f(i1 true)
  %c2 = icmp eq ptr %p, %q
  call void @f(i1 %c2)
  br label %EXIT
B:
  call void @f(i1 false)
  %c3 = icmp eq ptr %p, %q
  call void @f(i1 %c3)
  br label %EXIT
EXIT:
  call void @llvm.lifetime.end.p0(ptr %q)
  ret void
}
declare void @f(i1)
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
