/* A5 from #43687: the address bytes copied with memcpy compare equal, but a
 * separate address comparison says "not equal". */
#include <stdio.h>
#include <string.h>

int main(void) {
    unsigned char u[sizeof(int *)];
    {
        int x[5];
        int *p = x;
        memcpy(&u, &p, sizeof(int *));
    }
    unsigned char v[sizeof(int *)];
    {
        int y[5];
        int *q = y;
        memcpy(&v, &q, sizeof(int *));
    }
    printf("A=%d B=%d\n",
           memcmp(&u, &v, sizeof(int *)),
           memcmp(&u, &v, sizeof(int *)) == 0);
    return 0;
}
