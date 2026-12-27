// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-exit: 0

// `-> some Iterator` without naming `Item`: the caller sees `Item` as the
// opaque type's own projection, which mono resolves through the concrete
// iterator. It used to resolve to an error type and crash post-mono verify.
module Test

import std.numeric.Int64
import std.iter.Iterator

struct C: Iterator {
    type Item = Int64
    var i: Int64;
    mutating func next() -> Int64? {
        if self.i <= 0 { return .None; }
        self.i -= 1;
        .Some(self.i)
    }
}

func countdown(from n: Int64) -> some Iterator { C(i: n) }

@main
func main() -> Int64 {
    var o = countdown(from: 2);
    let v = o.next();
    if not v.isSome { return 1; }
    var n = 0;
    while let .Some(_) = o.next() { n += 1; }
    if n != 1 { return 2; }
    0
}
