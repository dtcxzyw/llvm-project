; Marker-free allocas are never reused by StackColoring (L1: slots without
; any lifetime intrinsic are always in scope). %a and %b have no markers and
; disjoint uses; %z has a marker pair so that the pass has "interesting"
; slots at all. Expected: no frame object is marked dead.
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)

define i32 @main(i1 %c) {
entry:
  %z = alloca [100 x i8]
  %a = alloca [100 x i8]
  %b = alloca [100 x i8]
  call void @llvm.lifetime.start.p0(ptr %z)
  call void @opaque(ptr %z)
  call void @llvm.lifetime.end.p0(ptr %z)
  br i1 %c, label %left, label %right
left:
  call void @opaque(ptr %a)
  br label %join
right:
  call void @opaque(ptr %b)
  br label %join
join:
  ret i32 0
}

define void @opaque(ptr %p) {
  ret void
}
