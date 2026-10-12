/* 5.2.1 (the measured 7zip/MyString.h pattern): both string objects have
 * escaped and both carry lifetime markers, so only the unconditional
 * "two allocas have different addresses" assumption can remove the
 * self-assignment check. This is the shape that regressed in llvm-test-suite
 * when the assumption was removed (nikic in rust#107975). */
struct CStringBase {
  char *chars;
  int length;
  CStringBase &operator=(const CStringBase &s) {
    if (&s == this)
      return *this;
    length = s.length;
    chars = s.chars;
    return *this;
  }
};

extern void escape(CStringBase *);
extern void sink(CStringBase *);
extern CStringBase make();

__attribute__((noinline)) void both_escaped() {
  CStringBase a, b;
  escape(&a);
  escape(&b);
  a = b; /* this = &a (alloca), &s = &b (alloca), both captured */
  sink(&a);
}
