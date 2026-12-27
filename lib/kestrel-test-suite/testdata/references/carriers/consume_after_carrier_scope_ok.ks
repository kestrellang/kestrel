// test: diagnostics
// stdlib: true

// The freeze ends with the carrier: once the struct holding the reference
// goes out of scope, or is itself moved away, the referent can be consumed.
module Test

import std.numeric.(Int64)

struct Bag: not Copyable { var n: Int64; }
struct Walk: not Copyable { let bag: &Bag; }
func sink(consuming b: Bag) { }
func drop(consuming w: Walk) { }

func scoped() {
    let bag = Bag(n: 1);
    {
        let r = &bag;
        let w = Walk(bag: r);
        let _ = w.bag.n;
    };
    sink(bag);
}

func movedAway() {
    let bag = Bag(n: 1);
    let r = &bag;
    let w = Walk(bag: r);
    drop(w);
    sink(bag);
}
