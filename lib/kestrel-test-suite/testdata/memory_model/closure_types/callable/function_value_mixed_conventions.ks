// test: execution
// stdlib: true
// expect-stdout: true false 11 11 3\n

// A function value whose signature mixes borrowed, `mutating` and by-value
// parameters fills a matching `some` slot: every function type conforms to
// its calling protocol built in, with `Args` its parameter tuple, so no std
// extension is needed for a `&T` or `mutating T` parameter.
module Test

func longer(a: &Int64, n: Int64) -> Bool { a > n }
func bump(mutating x: Int64, by: Int64) { x = x + by }
func addRef(a: &Int64, b: &Int64) -> Int64 { a + b }

func check(s: Int64, n: Int64, f: some (&Int64, Int64) -> Bool) -> Bool { f(s, n) }
func apply(mutating x: Int64, f: some (mutating Int64, Int64) -> ()) { f(x, 4) }
func twice(mutating x: Int64, f: some mutating (mutating Int64, Int64) -> ()) { f(x, 2); f(x, 2) }
func sum(a: Int64, b: Int64, f: some (&Int64, &Int64) -> Int64) -> Int64 { f(a, b) }

@main
func main() -> lang.i64 {
    var v: Int64 = 3;
    apply(v, bump);
    let view: (mutating Int64, Int64) -> () = bump;
    twice(v, view);
    let counter: (&Int64, Int64) -> Bool = longer;
    print("\(check(5, 3, longer)) \(check(2, 3, counter)) \(v) \(sum(5, 6, addRef)) ");
    var w: Int64 = 1;
    apply(w, { (x, by) in x = x + by - 2 });
    print("\(w)\n");
    0
}
