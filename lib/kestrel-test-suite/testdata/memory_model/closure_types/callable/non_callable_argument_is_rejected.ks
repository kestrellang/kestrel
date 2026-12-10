// test: diagnostics
// stdlib: true

// docs/plans/closure-types/closure-types-design.md: a `some (A) -> R`
// parameter only takes values whose type conforms to `Callable` with the
// matching signature.
module Test

import std.numeric.Int64

func apply(f: some (Int64) -> Int64, x: Int64) -> Int64 { f(x) }

struct NotCallable {}

func main() -> lang.i64 {
    let n = NotCallable();
    apply(n, 1) // ERROR(E107)
}
