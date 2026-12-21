// test: diagnostics
// stdlib: true

// docs/plans/closure-types/closure-types-design.md: calling a
// `some consuming` value goes through `callOnce`, which consumes it, so a
// second call is a use after move.
module Test

import std.numeric.Int64

func runTwice(consuming f: some consuming () -> Int64) -> Int64 {
    let a = f();
    let b = f(); // ERROR(E500)
    a + b
}

func main() -> lang.i64 { 0 }
