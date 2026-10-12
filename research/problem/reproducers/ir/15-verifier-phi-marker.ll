; JumpThreading-style PHI of lifetime operands: rejected by the verifier after
; #149310 because the operand is no longer a single alloca definition.
define void @phi_marker(i1 %c, ptr %alt) {
  %a = alloca i32
  %sel = select i1 %c, ptr %a, ptr %alt
  call void @llvm.lifetime.start.p0(ptr %sel)
  call void @llvm.lifetime.end.p0(ptr %sel)
  ret void
}
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
