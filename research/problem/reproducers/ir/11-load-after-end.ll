; #157852: a load from an alloca outside its lifetime returns poison.
; Predict: instsimplify/DSE fold or leave the load; the load must not be
; turned into a real read of a live slot.
define i32 @f() {
  %a = alloca i32
  call void @llvm.lifetime.start.p0(ptr %a)
  store i32 42, ptr %a
  call void @llvm.lifetime.end.p0(ptr %a)
  %v = load i32, ptr %a
  ret i32 %v
}
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
