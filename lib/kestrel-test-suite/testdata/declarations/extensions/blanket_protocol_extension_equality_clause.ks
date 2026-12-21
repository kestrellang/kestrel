// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-exit: 0

// A blanket `extend P: Q where Assoc = X` conforms exactly the conformers of
// `P` whose binding matches, and supplies them `Q`'s requirements. It used to
// report E454/E455 on matching types and claim the conformance for every
// conformer of `P`.
module Test

import std.numeric.Int64
import std.iter.Iterator

enum YieldState[Y, R] { case Yielded(Y) case Returned(R) }

protocol Yieldable {
    type Yield
    type Return
    mutating func resume() -> YieldState[Yield, Return]
}

extend Yieldable: Iterator where Return = () {
    type Item = Yield
    public mutating func next() -> Optional[Yield] {
        match self.resume() {
            .Yielded(v) => .Some(v),
            .Returned(_) => .None
        }
    }
}

struct Countdown: Yieldable {
    type Yield = Int64
    type Return = ()
    var i: Int64;
    mutating func resume() -> YieldState[Int64, ()] {
        if self.i <= 0 { return .Returned(()); }
        let v = self.i;
        self.i = v - 1;
        .Yielded(v)
    }
}

struct Lexer: Yieldable {
    type Yield = Int64
    type Return = Int64
    var k: Int64;
    mutating func resume() -> YieldState[Int64, Int64] { .Returned(42) }
}

func sum[I](it: I) -> Int64 where I: Iterator, I.Item = Int64 {
    var t: Int64 = 0;
    var j = it;
    for x in j { t += x; };
    t
}

@main
func main() -> Int64 {
    var total = 0;
    for x in Countdown(i: 3) { total += x; }
    if total != 6 { return 1; }
    if sum(Countdown(i: 4)) != 10 { return 2; }
    var l = Lexer(k: 0);
    match l.resume() { .Yielded(_) => { return 3; }, .Returned(r) => { if r != 42 { return 4; } } };
    0
}
