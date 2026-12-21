// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, Syntax: a function type
// is a bound in a where clause too, `where F: (A) -> R`, with the same
// meaning as `some (A) -> R`.
module Test

import std.numeric.Int64

func apply[F](f: F, x: Int64) -> Int64 where F: (Int64) -> Int64 { f(x) }
func countUp[F](mutating f: F) -> Int64 where F: mutating () -> Int64 { f() + f() }

struct Counter { var n: Int64 }
extend Counter: MutatingCallable {
    type Args = ();
    type Result = Int64;
    public mutating func callMutating(args: ()) -> Int64 {
        self.n = self.n + 1;
        self.n
    }
}

func inc(x: Int64) -> Int64 { x + 1 }

@main
func main() -> lang.i64 {
    if apply(inc, 1) != 2 { return 1; }
    let k = 5;
    if apply({ it + k }, 1) != 6 { return 2; }
    var c = Counter(n: 0);
    if countUp(c) != 3 { return 3; }
    0
}
