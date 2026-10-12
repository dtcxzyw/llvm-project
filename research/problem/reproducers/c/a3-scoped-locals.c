/* A3 from issue #45725 (Eli Friedman): two scoped locals have the same
 * run-time address, but the comparison is folded to false. */
#include <stdio.h>
void z(long *p) { printf("z(%p)\n", (void *)p); }
int main(void) {
    long raddr1, raddr2;
    { long r; z(&r); raddr1 = (long)&r; }
    { long r; z(&r); raddr2 = (long)&r; }
    printf("raddr1=%ld raddr2=%ld eq=%d diff=%ld\n",
           raddr1, raddr2, raddr1 == raddr2, raddr2 - raddr1);
    /* Observing the same two addresses as integers: they are equal and the
     * difference is 0, yet the pointer/integer comparison above is folded. */
    return 0;
}
