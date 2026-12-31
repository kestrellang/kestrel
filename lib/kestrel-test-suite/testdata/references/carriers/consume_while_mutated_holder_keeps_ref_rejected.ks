// test: diagnostics
// stdlib: true

// A `&T` argument may be kept by what the call can write, so the argument
// can't be consumed while that is in scope.
module Test

struct Bag: not Copyable { var n: Int64 }
struct Walk {
    var bag: &Bag
    mutating func move(to bag: &Bag) { self = Walk(bag: bag); }
}
func sink(consuming b: Bag) { }

func main2() -> Int64 {
    let first = Bag(n: 1);
    let second = Bag(n: 2);
    var w = Walk(bag: first);
    w.move(to: second);
    sink(second); // ERROR(E498): cannot consume 'second' while a reference into it is live
    w.bag.n
}
