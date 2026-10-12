/* 5.2.1: the C++ self-assignment check through sret/byval. The measured
 * optimization is folding `&s == this` to false after inlining. */
struct CString {
  char *data;
  int len;
  CString &operator=(const CString &s) {
    if (&s == this)
      return *this;
    data = s.data;
    len = s.len;
    return *this;
  }
};

CString make(CString a) {
  CString t;
  t = a;              /* &a is a byval argument, &t is an alloca */
  return t;           /* NRVO: the return value is the sret argument */
}

int main() {
  CString x{nullptr, 0};
  CString y = make(x);
  return y.len;
}
