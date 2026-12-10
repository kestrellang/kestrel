// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, Syntax: `some (A) -> R`
// is sugar for a generic over the calling protocols, so a named function, a
// capturing closure literal, an `it` literal and a boxed `any` closure all
// pass to it, and `f(x)` calls through `Callable.call`.
module Test

import std.numeric.Int64

func apply(f: some (Int64) -> Int64, x: Int64) -> Int64 { f(x) }
func both(f: some (Int64, Int64) -> Int64) -> Int64 { f(3, 4) }
func inc(x: Int64) -> Int64 { x + 1 }

@main
func main() -> lang.i64 {
    if apply(inc, 1) != 2 { return 1; }
    let k = 10;
    if apply({ (x: Int64) in x + k }, 1) != 11 { return 2; }
    if apply({ it * 3 }, 2) != 6 { return 3; }
    if both({ (a, b) in a * b }) != 12 { return 4; }
    let g: any (Int64) -> Int64 = { (x: Int64) in x * k };
    if apply(g, 3) != 30 { return 5; }
    0
}
