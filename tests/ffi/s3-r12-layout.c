/* aggregate layout differential (clang oracle side). Must print
 * byte-identical output to tests/ffi/s3-r12-layout.ore run. Uses fixed-width
 * types matching ORE: i8=int8_t, int=int64_t, bool=_Bool, f32=float,
 * float=double, ptr<T>=void*. */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

struct S8 { int8_t a, b; };
struct Pad { int8_t a; int64_t b; };
struct Mixed { int8_t a; int64_t b; _Bool c; float d; void *e; };
struct FP { float a; double b; float c; };
struct Nest { int64_t a; struct Mixed b; int16_t c; };
struct Ptrs { void *a, *b; };

#define DUMP2(n, t, f0, f1) \
    printf("%s %zu %zu %zu %zu -1 -1 -1\n", n, sizeof(struct t), _Alignof(struct t), offsetof(struct t, f0), offsetof(struct t, f1))
#define DUMP5(n, t, f0, f1, f2, f3, f4) \
    printf("%s %zu %zu %zu %zu %zu %zu %zu\n", n, sizeof(struct t), _Alignof(struct t), offsetof(struct t, f0), offsetof(struct t, f1), offsetof(struct t, f2), offsetof(struct t, f3), offsetof(struct t, f4))
#define DUMP3(n, t, f0, f1, f2) \
    printf("%s %zu %zu %zu %zu %zu -1 -1\n", n, sizeof(struct t), _Alignof(struct t), offsetof(struct t, f0), offsetof(struct t, f1), offsetof(struct t, f2))

int main(void) {
    DUMP2("S8", S8, a, b);
    DUMP2("Pad", Pad, a, b);
    DUMP5("Mixed", Mixed, a, b, c, d, e);
    DUMP3("FP", FP, a, b, c);
    DUMP3("Nest", Nest, a, b, c);
    DUMP2("Ptrs", Ptrs, a, b);
    return 0;
}
