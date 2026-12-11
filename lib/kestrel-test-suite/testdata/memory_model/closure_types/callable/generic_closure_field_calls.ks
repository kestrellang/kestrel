// test: execution
// stdlib: true
// expect-exit: 0

// A struct generic over its closure (`F: mutating (A) -> R`, how std's lazy
// adapters hold theirs) calls the stored field through the calling
// protocols: `callMutating` lends the field in place, so its state persists
// between calls; a zero-arg call works like any other; and a `&F` ref field
// calls the closure it points at.
module Test

import std.numeric.Int64

struct Counter { var n: Int64 }
extend Counter: MutatingCallable {
    type Args = ();
    type Result = Int64;
    public mutating func callMutating(args: ()) -> Int64 {
        self.n = self.n + 1;
        self.n
    }
}

struct Holder[F] where F: mutating () -> Int64, F: not Copyable, F: not Static {
    var f: F
    mutating func run() -> Int64 { self.f() }
}

struct Scaler[F] where F: mutating (Int64) -> Int64, F: not Copyable, F: not Static {
    var f: F
    mutating func run(x: Int64) -> Int64 { self.f(x) }
}

struct Viewer[F] where F: (Int64) -> Bool, F: not Copyable, F: not Static {
    let predicate: &F
    func test(x: Int64) -> Bool { self.predicate(x) }
}

func hold[F](consuming f: F) -> Holder[F] where F: mutating () -> Int64, F: not Copyable, F: not Static {
    Holder(f: f)
}

func scale[F](consuming f: F) -> Scaler[F] where F: mutating (Int64) -> Int64, F: not Copyable, F: not Static {
    Scaler(f: f)
}

func viewing[F](f: F, x: Int64) -> Bool where F: (Int64) -> Bool, F: not Copyable, F: not Static {
    let p = &f;
    Viewer(predicate: p).test(x)
}

@main
func main() -> lang.i64 {
    var counter = hold(Counter(n: 0));
    counter.run();
    if counter.run() != 2 { return 1; }
    let k = 10;
    var s = scale { it * k };
    if s.run(3) != 30 { return 2; }
    if not viewing({ it > 2 }, 3) { return 3; }
    0
}
