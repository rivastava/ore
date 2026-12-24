/* foreign providers (clang-compiled oracle, never production truth):
 * float/double/_Bool identity functions for the FP/bool conformance test. */
float ore_f32id(float x) { return x; }
double ore_f64id(double x) { return x; }
_Bool ore_bid(_Bool b) { return b; }
