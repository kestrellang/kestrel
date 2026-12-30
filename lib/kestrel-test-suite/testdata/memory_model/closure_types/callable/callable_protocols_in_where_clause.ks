// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, Syntax: the calling
// protocols can be named directly, with `Args` / `Result` pinned in the
// where clause; `some (A) -> R` is sugar for exactly this.
module Test

import std.numeric.Int64

func apply[F](f: F, x: Int64) -> Int64
    where F: Callable, F: not Static, F.Args = (Int64,), F.Result = Int64
{
    f(x)
}

func inc(x: Int64) -> Int64 { x + 1 }

@main
func main() -> lang.i64 {
    if apply(inc, 1) != 2 { return 1; }
    if apply({ it * 2 }, 4) != 8 { return 2; }
    0
}
