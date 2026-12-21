// test: execution
// stdlib: true
// expect-exit: 0

// `let f = bump` keeps `bump`'s `mutating` parameter, so `f(n)` passes `n` by
// reference. Today the unannotated value's type forgets the mode (every
// parameter of a named function gets the default convention), the call passes
// `n` by value, and `bump` dereferences it: a segfault. Annotating the binding
// as `(mutating Int64) -> ()` works.
module Test

func bump(mutating n: Int64) { n += 5; }

@main
func main() -> Int64 {
    var n = 1;
    let f = bump;
    f(n);
    if n != 6 { return 1 }
    0
}
