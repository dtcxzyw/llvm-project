; #54002 family: the unescaped-allocation fold is still present, but its scope
; is limited by the capture tracker. @fold_isolated observes the malloc result
; nowhere else, so the comparison folds to false. In @test the pointer is
; passed to @helper (a capture), so the fold is suppressed, even though
; @helper performs a second observation of the same value.
@g = external global ptr

define void @init() {
  %guess = inttoptr i64 5839400 to ptr
  store ptr %guess, ptr @g
  ret void
}

; Folded: malloc result is only used by this comparison.
define i1 @fold_isolated() {
  %p = call ptr @malloc(i64 4)
  %guess = load ptr, ptr @g, align 8, !nonnull !{}
  %cmp = icmp eq ptr %p, %guess
  ret i1 %cmp
}

; Not folded: the pointer escapes into @helper, which performs a second
; observation of the same address.
define i1 @helper(ptr %p) {
  %guess = load ptr, ptr @g, align 8, !nonnull !{}
  %cmp = icmp eq ptr %p, %guess
  ret i1 %cmp
}

define i1 @test() {
  %p = call ptr @malloc(i64 4)
  %guess = load ptr, ptr @g, align 8, !nonnull !{}
  %cmp = icmp eq ptr %p, %guess
  %cmp2 = call i1 @helper(ptr %p)
  %res = icmp eq i1 %cmp, %cmp2
  ret i1 %res
}

; Recent LLVM keys the fold off the alloc-family attributes (added by
; InferFunctionAttrs / clang), not just the libc name.
declare ptr @malloc(i64) allockind("alloc,uninitialized") allocsize(0)
