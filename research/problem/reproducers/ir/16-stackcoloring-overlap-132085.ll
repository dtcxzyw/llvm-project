; #132085 simpler reproducer, modernized: lifetimes are properly nested, the
; allocations overlap for part of their lives, but first-use narrowing makes
; StackColoring treat them as disjoint.
;   lli <file>                                     -> exit 1
;   lli --stackcoloring-lifetime-start-on-first-use=0 <file> -> exit 0
define i32 @main() {
entry:
  %a = alloca [1000 x i8]
  %b = alloca [1000 x i8]
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @llvm.lifetime.start.p0(ptr %b)
  call void @llvm.lifetime.end.p0(ptr %b)
  %0 = icmp eq ptr %a, %b
  call void @llvm.lifetime.end.p0(ptr %a)
  %1 = zext i1 %0 to i32
  ret i32 %1
}
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
