// test: diagnostics
// stdlib: true

// docs/plans/closure-types/closure-types-design.md, Error cases: an
// `any consuming` closure is move-only, and calling it consumes it.
module Test

import std.numeric.Int64

func runTwice(consuming f: any consuming () -> Int64) -> Int64 {
    let a = f();
    let b = f(); // ERROR(E500)
    a + b
}

func main() -> lang.i64 { 0 }
