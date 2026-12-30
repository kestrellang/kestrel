// test: execution
// stdlib: true
// expect-stdout: 6 7 6\n

// A `&T` tuple element passed to a function value (`f(a.0)` on `a: (&T,)`,
// the shape of std's borrowed-parameter `Callable` witnesses) decays to the
// parameter's type, and a `(&T) -> R` value is called with the same ABI as a
// `(T) -> R` one.
module Test

func viaTuple(f: (&Int64) -> Int64, a: (&Int64,)) -> Int64 { f(a.0) }
func viaRef(f: (&Int64) -> Int64, r: &Int64) -> Int64 { f(r) }
func byValue(f: (Int64) -> Int64, r: &Int64) -> Int64 { f(r) }

@main
func main() -> lang.i64 {
    let x = 5;
    let rx = &x;
    let a = viaTuple({ it + 1 }, (rx,));
    let b = viaRef({ it + 2 }, rx);
    let c = byValue({ it + 1 }, rx);
    print("\(a) \(b) \(c)\n");
    0
}
