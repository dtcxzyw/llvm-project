; #194940: GVN load-PRE used to hoist this load above the lifetime.start into
; the cold block, which under memtag sanitizers traps and which is
; incompatible with the documented poison semantics.
; Expected after the fix: the load is not moved into @cold.
target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"

declare void @opaque(ptr)

define void @reproducer(ptr %out, i1 %cond) {
entry:
  %s = alloca [80 x i8], align 8
  br i1 %cond, label %merge, label %cold

cold:
  store ptr null, ptr inttoptr (i64 8 to ptr), align 8
  br label %merge

merge:
  call void @llvm.lifetime.start.p0(ptr %s)
  %s.gep = getelementptr inbounds i8, ptr %s, i64 80
  %v = load i16, ptr %s.gep, align 8
  store i16 %v, ptr %out, align 2
  call void @opaque(ptr %s)
  call void @llvm.lifetime.end.p0(ptr %s)
  ret void
}

declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
