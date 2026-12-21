// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, "Calling-convention
// pairing": a `mutating` param of an `any` or `some` closure type is a
// `&mutating A` element of `Args`, so the call passes the caller's place and
// the body's writes land in it. Known gap (closure-types plan, PR 4): the
// call through the calling protocols does not yet map the argument to a place.

module Test

import std.numeric.Int64

func bumpAny(f: any (mutating Int64) -> ()) -> Int64 {
    var x = 1;
    f(x);
    f(x);
    x
}

func bumpSome(f: some (mutating Int64) -> ()) -> Int64 {
    var x = 1;
    f(x);
    x
}

@main
func main() -> Int64 {
    if bumpAny { (mutating v) in v = v * 3 } != 9 { return 1; }
    if bumpSome { (mutating v) in v = v + 5 } != 6 { return 2; }
    0
}
