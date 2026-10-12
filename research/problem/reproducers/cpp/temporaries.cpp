/* D3 (#43598): C++ temporary argument copies get no lifetime markers from
 * clang, so the stack frame is the sum of all temporaries. */
struct test {
  test(test &&);
  void Extend(test v);
  int data_[4096];
};
test test_func(test t) {
  t.Extend(static_cast<test &&>(t));
  t.Extend(static_cast<test &&>(t));
  return t;
}
