// test: diagnostics
// stdlib: true

// A named function with a `mutating` parameter is a `(mutating T) -> R`
// value: it can't fill a slot whose parameter is by value, whether a `some`
// slot (its `Args` differ) or a function-view parameter or binding.
module Test

func bump(mutating x: Int64, by: Int64) { x = x + by }
func run(f: some (Int64, Int64) -> ()) { f(1, 2) }
func runView(f: (Int64, Int64) -> ()) { f(1, 2) }

@main
func main() -> lang.i64 {
    run(bump); // ERROR: type mismatch
    runView(bump); // ERROR: convention mismatch: cannot pass a mutating closure where a non-mutating parameter is expected
    let view: (Int64, Int64) -> () = bump; // ERROR: convention mismatch: cannot pass a mutating closure where a non-mutating parameter is expected
    0
}
