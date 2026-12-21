// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, "Generics, protocols and
// extensions": a user type conforms to the calling protocols by hand, and
// call syntax `f(x)` on it dispatches to the strongest call it offers.
module Test

import std.numeric.Int64

struct Adder { let base: Int64 }
extend Adder: Callable {
    type Args = (Int64, Int64);
    type Result = Int64;
    public func call(args: (Int64, Int64)) -> Int64 { self.base + args.0 + args.1 }
}

struct Counter { var n: Int64 }
extend Counter: MutatingCallable {
    type Args = ();
    type Result = Int64;
    public mutating func callMutating(args: ()) -> Int64 {
        self.n = self.n + 1;
        self.n
    }
}

func sum(f: some (Int64, Int64) -> Int64) -> Int64 { f(1, 2) }
func twice(mutating f: some mutating () -> Int64) -> Int64 { f() + f() }

@main
func main() -> lang.i64 {
    let a = Adder(base: 10);
    if a(1, 1) != 12 { return 1; }
    if sum(a) != 13 { return 2; }
    var c = Counter(n: 0);
    if c() != 1 { return 3; }
    if twice(c) != 5 { return 4; }
    if c.n != 3 { return 5; }
    0
}
