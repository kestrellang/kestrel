// test: execution
// stdlib: true
// expect-stdout: 5\n5\ndeinit sees 5\nbag freed\ndrop loop\nafter loop\n
//
// A for loop's hidden iterator drops when the loop exits, not at the end of
// the function. `W` borrows `bag` and reads it in its deinit; it used to run
// after `sink(bag)` freed the bag (a use-after-free the borrow checker could
// not see, since it already took the iterator to end with the loop).
module Test

struct Bag: not Copyable {
    var items: Array[Int64];
    deinit { println("bag freed"); }
}

struct W: Iterator, not Copyable {
    type Item = Int64
    let b: &Bag;
    var i: Int64;
    deinit { println("deinit sees \(self.b.items(0))"); }
    mutating func next() -> Optional[Int64] {
        if self.i >= 2 { return .None; }
        self.i += 1;
        .Some(self.b.items(0))
    }
}

struct Noisy: Iterator, not Copyable {
    type Item = Int64
    var k: Int64;
    deinit { println("drop loop"); }
    mutating func next() -> Optional[Int64] { self.k += 1; .Some(self.k) }
}

func sink(consuming b: Bag) {}

@main
func main() {
    let bag = Bag(items: [5]);
    let rb = &bag;
    for x in W(b: rb, i: 0) { println("\(x)"); }
    sink(bag);
    for x in Noisy(k: 0) { if x == 2 { break; } }
    println("after loop");
}
