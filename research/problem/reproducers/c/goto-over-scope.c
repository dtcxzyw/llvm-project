/* D1 (#28641): control can jump over lifetime.start, so clang cannot always
 * emit balanced markers. The address of tmp escapes so it cannot be promoted,
 * preserving the scope structure. Check the emitted IR for the marker
 * placement: the `goto label` path reaches the end marker without having
 * executed the start marker. */
extern void sink(int *);
int res;

void f(int cond) {
  if (cond)
    goto label;
  {
    int tmp;
  label:
    sink(&tmp);
    res = tmp;
  }
}

int main(int argc, char **argv) {
  f(argc > 1);
  return res;
}
