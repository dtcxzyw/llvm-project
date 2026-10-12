; #132085 second reproducer: a store to live %b clobbers live %a because the
; slots are merged.
;   lli <file>                                     -> exit 42
;   lli --stackcoloring-lifetime-start-on-first-use=0 <file> -> exit 0
define i32 @main() {
entry:
  %a = alloca i32
  %b = alloca i32
  %p = alloca ptr
  store ptr null, ptr %p
  br label %bb2
bb2:
  %i = phi i32 [ 2, %entry ], [ %2, %bb4 ]
  call void @llvm.lifetime.start.p0(ptr %a)
  %0 = load ptr, ptr %p
  %1 = icmp eq ptr %0, null
  br i1 %1, label %bb4, label %bb3
bb3:
  store i32 0, ptr %0
  br label %bb4
bb4:
  call void @llvm.lifetime.start.p0(ptr %b)
  store volatile i32 42, ptr %b
  call void @llvm.lifetime.end.p0(ptr %b)
  store ptr %a, ptr %p
  %r = load i32, ptr %a
  call void @llvm.lifetime.end.p0(ptr %a)
  %2 = add nsw i32 %i, -1
  %3 = icmp eq i32 %2, 0
  br i1 %3, label %bb5, label %bb2
bb5:
  ret i32 %r
}
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
