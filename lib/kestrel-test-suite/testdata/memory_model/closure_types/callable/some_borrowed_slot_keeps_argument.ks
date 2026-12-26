// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, "Labels and parameter
// conventions": a borrowed parameter is a `&T` element of `Args`, so
// `some (&T) -> Bool` borrows its argument and the caller keeps it.
// Today the `&` is dropped while lowering the function type, the slot takes
// `T` by value, and the second use of `value` is a double consume.
module Test

import std.numeric.Int64

struct Res: not Copyable { var n: Int64 }

func keepIf[T](consuming value: T, where predicate: some (&T) -> Bool) -> T? where T: not Copyable {
    if predicate(value) { .Some(value) } else { .None }
}

@main
func main() -> lang.i64 {
    if let .Some(r) = keepIf(Res(n: 5), where: { it.n > 3 }) {
        if r.n != 5 { return 2; }
    } else {
        return 1;
    }
    0
}
