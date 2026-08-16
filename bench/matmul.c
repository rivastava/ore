#include <stdio.h>
#include <stdlib.h>
int main(void) {
    long long n = 300;
    long long *a = malloc(sizeof(long long)*n*n);
    long long *b = malloc(sizeof(long long)*n*n);
    long long *c = malloc(sizeof(long long)*n*n);
    long long i = 0, v = 1;
    while (i < n*n) { a[i] = v; v = (v*1103515245+12345) & 0x7fffffff; b[i] = v; i++; }
    i = 0;
    while (i < n) {
        long long k = 0;
        while (k < n) {
            long long sum = 0;
            long long j = 0;
            while (j < n) { sum = sum + a[i*n+j]*b[j*n+k]; j++; }
            c[i*n+k] = sum;
            k++;
        }
        i++;
    }
    printf("%lld\n%lld\n%lld\n", c[0], c[n*n-1], c[123]);
    return 0;
}
