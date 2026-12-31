// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, "Closure literal types"
// and the capture rule: a literal returned as `some (A) -> R` has its own
// type and captures by value, so it outlives the frame with no box. Each
// counter keeps its own state across calls.
module Test

import std.numeric.Int64

func makeCounter(start: Int64) -> some mutating () -> Int64 {
    var n = start;
    { n = n + 1; n }
}
func adder(k: Int64) -> some (Int64) -> Int64 { { it + k } }
func constant[T](x: T) -> some () -> T where T: Copyable { { x } }

@main
func main() -> lang.i64 {
    var a = makeCounter(10);
    var b = makeCounter(0);
    a();
    a();
    if a() != 13 { return 1; }
    if b() != 1 { return 2; }
    let add5 = adder(5);
    if add5(2) != 7 { return 3; }
    let c = constant(42);
    if c() != 42 { return 4; }
    0
}
