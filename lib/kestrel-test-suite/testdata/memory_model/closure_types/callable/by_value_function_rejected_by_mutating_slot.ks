// test: diagnostics
// stdlib: true

// A function that takes a parameter by value can't stand in for one whose
// parameter is `mutating`: the slot passes that argument by address. A
// closure that calls it fits.
module Test

func show(x: Int64, by: Int64) { print("\(x + by)\n") }
func run(f: (mutating Int64, Int64) -> ()) { var v: Int64 = 1; f(v, 1) }

@main
func main() -> lang.i64 {
    let view: (mutating Int64, Int64) -> () = show; // ERROR: convention mismatch: cannot pass a function with a by-value parameter where a mutating parameter is expected
    run(show); // ERROR: convention mismatch: cannot pass a function with a by-value parameter where a mutating parameter is expected
    let wrapped: (mutating Int64, Int64) -> () = { (x, by) in show(x, by) };
    run(wrapped);
    0
}
