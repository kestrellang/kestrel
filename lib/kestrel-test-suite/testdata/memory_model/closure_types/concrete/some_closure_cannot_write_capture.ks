// test: diagnostics
// stdlib: true

// docs/plans/closure-types/closure-types-design.md, Rule 1: a `some (A) -> R`
// holder calls shared, so the literal it gets may not write its captures.
module Test

import std.numeric.Int64

func apply(f: some (Int64) -> Int64, x: Int64) -> Int64 { f(x) }

func main() {
    var total = 0;
    apply({ total = total + it; total }, 1); // ERROR(E603): cannot assign to captured variable 'total'
}
