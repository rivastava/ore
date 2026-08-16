#include <stdio.h>
int main() {
    long long n = 27, steps = 0, maxval = n;
    while (n != 1) {
        if (n % 2 == 0) n = n / 2;
        else n = 3 * n + 1;
        if (n > maxval) maxval = n;
        steps++;
    }
    printf("%lld\n%lld\n", steps, maxval);
    return 0;
}
