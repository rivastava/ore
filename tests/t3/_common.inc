// Shared witness types: Tok<T> is an ordinary generic move-only nominal
// type (move-only through its Atomic<T> field, no Handle special-casing).
struct Tok<T> { v: T, n: int }
fn eat(x: Tok<Atomic<int>>) -> int { return x.n; }
fn mk() -> Tok<Atomic<int>> { return Tok<Atomic<int>>(atomic_new(1), 5); }
