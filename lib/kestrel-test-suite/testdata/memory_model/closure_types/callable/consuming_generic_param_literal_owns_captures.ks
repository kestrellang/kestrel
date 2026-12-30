// test: execution
// stdlib: true
// expect-exit: 0

// A closure literal handed to a `consuming` generic parameter may be stored
// past the caller's frame (a lazy iterator adapter), so it owns its
// captures, as an `any` closure does. Here the adapter outlives `k`'s frame.
module Test

import std.numeric.Int64
import std.iter.Iterator

func scaled(xs: [Int64]) -> any Iterator[Item = Int64] {
    let k = 3;
    xs.iter().map { it * k }
}

@main
func main() -> lang.i64 {
    var total = 0;
    for x in scaled([1, 2]) { total += x; }
    if total != 9 { return 1; }
    0
}
