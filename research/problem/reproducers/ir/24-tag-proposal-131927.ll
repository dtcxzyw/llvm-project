; tmiasko's marker-insertion proposal (#45725 comment 36) simulated by hand:
; two allocas whose use regions are disjoint (so StackColoring would merge
; them) plus inserted "tags" at entry: start(x); start(y); end(y); end(x).
;
; Baseline:              frame object merged (fi#1: dead)
; With tags:             tags prevent the merge, but only because a second
;                        marker pair makes the slot "degenerate" conservative;
; After one InstCombine:  the empty tag pairs are deleted again (starts 4 -> 1,
;                        ends 4 -> 2), i.e. the protection is not durable.
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
@ga = global i64 0
@gp = global i64 0

define void @use(ptr) {
  ret void
}

define i32 @main() {
entry:
  %x = alloca [100 x i8]
  %y = alloca [100 x i8]
  ; inserted tags
  call void @llvm.lifetime.start.p0(ptr %x)
  call void @llvm.lifetime.start.p0(ptr %y)
  call void @llvm.lifetime.end.p0(ptr %y)
  call void @llvm.lifetime.end.p0(ptr %x)
  ; disjoint use regions
  call void @llvm.lifetime.start.p0(ptr %x)
  call void @use(ptr %x)
  call void @llvm.lifetime.end.p0(ptr %x)
  call void @llvm.lifetime.start.p0(ptr %y)
  call void @use(ptr %y)
  call void @llvm.lifetime.end.p0(ptr %y)
  %xi = ptrtoint ptr %x to i64
  store i64 %xi, ptr @ga
  %yi = ptrtoint ptr %y to i64
  store i64 %yi, ptr @gp
  %r = call i32 @observe()
  ret i32 %r
}

define i32 @observe() {
  %la = load i64, ptr @ga
  %lb = load i64, ptr @gp
  %d = sub i64 %la, %lb
  %eq = icmp eq i64 %d, 0
  %r = zext i1 %eq to i32
  ret i32 %r
}
