// test: execution
// stdlib: true
// expect-exit: 0

// `let f = bump` keeps `bump`'s `mutating` parameter, so `f(n)` passes `n` by
// reference with no annotation. The value's type once forgot the mode, and
// `bump` dereferenced a by-value argument.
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
