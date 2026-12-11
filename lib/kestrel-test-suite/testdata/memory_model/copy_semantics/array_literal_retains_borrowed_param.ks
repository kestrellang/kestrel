// test: execution
// stdlib: true

// An array literal holding a borrowed `Cloneable` parameter must retain (clone)
// it. It once took the borrowed buffer without a retain, so the literal and the
// caller's array shared storage at refcount 1: writing through the literal's
// element changed the caller's array, and both dropped the buffer (a double
// free). Found while writing `std.files.Glob`'s brace expansion.

module Test

func wrap(chars: Array[Int64]) -> Array[Array[Int64]] {
    [chars]
}

@main
func main() -> lang.i64 {
    let c = [1, 2, 3];
    var outer = wrap(c);
    var element = outer.popLast() ?? [];
    if element.count != 3 { return 1 }
    element(0) = 99;
    if c(0) != 1 { return 2 }
    if element(0) != 99 { return 3 }
    0
}
