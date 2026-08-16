#include <stdio.h>
int main() {
    long long count = 0;
    for (long long n = 2; n < 300000; n++) {
        long long isprime = 1;
        for (long long d = 2; d * d <= n; d++) {
            if (n % d == 0) { isprime = 0; break; }
        }
        if (isprime) count++;
    }
    printf("%lld\n", count);
    return 0;
}
