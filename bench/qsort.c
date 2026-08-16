#include <stdio.h>
void qsort_(long long* arr, long long lo, long long hi) {
    if (lo < hi) {
        long long pivot = arr[hi];
        long long i = lo - 1;
        long long j = lo;
        while (j < hi) {
            if (arr[j] < pivot) {
                i = i + 1;
                long long tmp = arr[i];
                arr[i] = arr[j];
                arr[j] = tmp;
            }
            j = j + 1;
        }
        long long tmp2 = arr[i + 1];
        arr[i + 1] = arr[hi];
        arr[hi] = tmp2;
        long long p = i + 1;
        qsort_(arr, lo, p - 1);
        qsort_(arr, p + 1, hi);
    }
}
int main(void) {
    long long n = 1000000;
    long long buf[1000000];
    unsigned long long state = 88172645463325252ULL;
    for (long long i = 0; i < n; i++) {
        state = state * 6364136223846793005ULL + 1442695040888963407ULL;
        buf[i] = (state >> 33) & 0xffffff;
    }
    qsort_(buf, 0, n - 1);
    long long ok = 1;
    for (long long i = 1; i < n; i++) if (buf[i] < buf[i-1]) ok = 0;
    printf("%lld\n%lld\n%lld\n", buf[0], buf[n-1], ok);
    return 0;
}
