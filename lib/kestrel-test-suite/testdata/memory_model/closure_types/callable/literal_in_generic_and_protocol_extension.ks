// test: execution
// stdlib: true
// expect-exit: 0

// A closure literal with its own type is generic over everything in scope
// where it is written: the parameters an `extend W[T]` binds, and `Self`
// inside a protocol extension (std's `Iterator.sum` folds with one).
module Test

import std.numeric.Int64

func apply[A](x: A, f: some (A) -> A) -> A { f(x) }

struct W[T] { var t: T }
extend W[T] where T: Copyable {
    func again() -> T { apply(self.t, { (x) in x }) }
}

protocol Source {
    type Item
    func fetch() -> Item
}
struct IntSource { var v: Int64 }
extend IntSource: Source {
    type Item = Int64;
    func fetch() -> Int64 { self.v }
}
extend Source where Item: Copyable {
    func fetchAgain() -> Item { apply(self.fetch(), { (x) in x }) }
}

@main
func main() -> lang.i64 {
    if W(t: 4).again() != 4 { return 1; }
    if IntSource(v: 7).fetchAgain() != 7 { return 2; }
    if [1, 2, 3].iter().sum() != 6 { return 3; }
    0
}
