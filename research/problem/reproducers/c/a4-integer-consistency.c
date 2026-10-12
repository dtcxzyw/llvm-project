/* A4 from #45725 (andres-erbsen): the pure-integer facts (x == y and
 * x - y == 0) are inconsistent with the compiler's folded `p.x != p.y`. */
#include <stdint.h>

struct pair { uintptr_t x; uintptr_t y; };
static inline struct pair equal_integers_from_different_allocations(void) {
  struct pair p = {0, 0};
  { int a[2] = {0, 0}; p.x = (uintptr_t)a; }
  { int b[2] = {0, 0}; p.y = (uintptr_t)b; }
  return p;
}

int nonequality(void) {
  struct pair p = equal_integers_from_different_allocations();
  return p.x != p.y; /* claim: 1 */
}

int difference(void) {
  struct pair p = equal_integers_from_different_allocations();
  return p.x - p.y; /* claim: 0 */
}

#if defined(__clang__)
__attribute__((optnone))
#elif defined(__GNUC__)
__attribute__((noipa))
#endif
int launch_missiles(void) { return 1; }

static inline int equal(uintptr_t x, uintptr_t y) {
  return x - y == y - x && x - y <= -(uintptr_t)1 / 2; /* 1 iff x == y */
}

int main(void) {
  struct pair p = equal_integers_from_different_allocations();
  if (p.x != p.y && equal(p.x, p.y)) {
    launch_missiles();
    return 1; /* contradiction observed */
  }
  return 0;
}
