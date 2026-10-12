; Dynamic (non-entry) allocas with stacksave/stackrestore: the InstSimplify
; fold is unsound here even without any lifetime markers (see the comment in
; haveNonOverlappingStorage).  %a is popped by the stackrestore and %b is
; then allocated at the same address.
;   lli <file>                 -> exit 1 (the two addresses are equal)
;   opt -passes=instsimplify   -> folds the comparison to false (exit 0)
declare ptr @llvm.stacksave()
declare void @llvm.stackrestore(ptr)

define i32 @main() {
entry:
  br label %first
first:
  %sp = call ptr @llvm.stacksave()
  %a = alloca [100 x i8]
  call void @opaque(ptr %a)
  call void @llvm.stackrestore(ptr %sp)
  br label %second
second:
  %b = alloca [100 x i8]
  %eq = icmp eq ptr %a, %b
  %r = zext i1 %eq to i32
  ret i32 %r
}

define void @opaque(ptr %p) {
  ret void
}
