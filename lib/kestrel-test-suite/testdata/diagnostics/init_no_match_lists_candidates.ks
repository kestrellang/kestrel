// test: diagnostics
// stdlib: true

// A call that matches no init reports once and names the inits it could
// have meant. It used to add `_ !: Hashable` for the element type it never
// learned. An iterator passed where an Iterable goes gets a hint.
module Test

func build() -> Int64 {
    let s = Set([1, 2, 3]); // ERROR(E113): no matching overload for 'Set'
    0
}

func fromIter() -> Int64 {
    let xs = [1, 2, 3];
    let s = Set[Int64](from: xs.iter()); // ERROR(E107): an Iterator is not Iterable
    s.count
}
