// test: execution
// stdlib: true
// expect-exit: 0

// Reading a copyable field through a move-only one ends its borrow with the
// read, so the whole value can still be moved. The borrow used to stay open to
// the end of the scope, and the move was an internal compiler error.
module Test

struct Inner: not Copyable { var n: Int64 }
struct Outer: not Copyable { var inner: Inner }

func read(consuming o: Outer) -> Int64 {
    let n = o.inner.n;
    let moved = o;
    n + moved.inner.n
}

@main
func main() -> Int64 {
    if read(Outer(inner: Inner(n: 2))) != 4 { return 1 }
    0
}
