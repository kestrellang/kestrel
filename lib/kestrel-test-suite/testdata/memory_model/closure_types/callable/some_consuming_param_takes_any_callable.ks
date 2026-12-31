// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, Coercions, Rule 1:
// calling only gets weaker, so every callable passes to a `some consuming`
// parameter, and a `some mutating` one takes shared-call values too.
module Test

import std.numeric.Int64

func once(consuming f: some consuming (Int64) -> Int64, x: Int64) -> Int64 { f(x) }
func twice(mutating f: some mutating (Int64) -> Int64) -> Int64 { f(1) + f(2) }
func inc(x: Int64) -> Int64 { x + 1 }

@main
func main() -> lang.i64 {
    if once(inc, 4) != 5 { return 1; }
    let k = 3;
    if once({ it * k }, 5) != 15 { return 2; }
    let g: any (Int64) -> Int64 = { it + k };
    if once(g, 1) != 4 { return 3; }
    let h: any consuming (Int64) -> Int64 = { it - 1 };
    if once(h, 1) != 0 { return 4; }
    var f = inc;
    if twice(f) != 5 { return 5; }
    0
}
