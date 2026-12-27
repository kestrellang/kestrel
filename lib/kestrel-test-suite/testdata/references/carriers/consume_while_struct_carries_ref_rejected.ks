// test: diagnostics
// stdlib: true

// Consuming a value while a struct built from a reference to it is still in
// scope is E498, the same rule as a bare `let r = &x`, even after the named
// reference itself was last read. A function that
// returns a reference-carrying struct borrows its argument for as long as the
// result lives, so `walk(bag)` freezes `bag` too.
module Test

import std.numeric.(Int64)

struct Bag: not Copyable { var n: Int64; }
struct Walk { let bag: &Bag; }
func walk(bag: Bag) -> Walk { let b = &bag; Walk(bag: b) }
func sink(consuming b: Bag) { }

func viaInit() -> Int64 {
    let bag = Bag(n: 1);
    let r = &bag;
    let w = Walk(bag: r);
    let n = r.n;
    sink(bag); // ERROR(E498): cannot consume 'bag' while a reference into it is live
    w.bag.n + n
}

func viaCall() -> Int64 {
    let bag = Bag(n: 1);
    let w = walk(bag);
    sink(bag); // ERROR(E498)
    w.bag.n
}

func viaDeinit() -> Int64 {
    let bag = Bag(n: 1);
    let w = walk(bag);
    deinit bag; // ERROR(E498)
    w.bag.n
}
