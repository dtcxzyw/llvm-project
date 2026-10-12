; #169361: %1 is assumed and branch-selected, so the bb1 path "cannot" be
; taken; but replacing %1 by true deletes the only overlapping-lifetime path,
; after which the two allocations may legally share an address.
define void @src() {
  %a = alloca ptr
  %b = alloca ptr
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @llvm.lifetime.end.p0(ptr %a)
  call void @llvm.lifetime.start.p0(ptr %b)
  call void @llvm.lifetime.end.p0(ptr %b)
  %1 = icmp ne ptr %a, %b
  call void @llvm.assume(i1 %1)
  br i1 %1, label %bb2, label %bb1
bb1:
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @llvm.lifetime.start.p0(ptr %b)
  call void @llvm.lifetime.end.p0(ptr %b)
  call void @llvm.lifetime.end.p0(ptr %a)
  br label %bb2
bb2:
  ret void
}
declare void @llvm.assume(i1)
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
