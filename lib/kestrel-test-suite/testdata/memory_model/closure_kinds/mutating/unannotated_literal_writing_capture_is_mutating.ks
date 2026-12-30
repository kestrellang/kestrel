// test: execution
// stdlib: true
// expect-exit: 0

// docs/design/closures.md, Inference: "Without an expected type, assignment
// through a capture implies `mutating`". A literal held in a `var` with no
// annotation that assigns, compound-assigns or calls a `mutating` method on a
// capture is a `mutating` closure, and each call writes back.
module Test

struct Counter {
    var n: Int64
    mutating func bump() { self.n = self.n + 1; }
}

@main
func main() -> Int64 {
    var n: Int64 = 0;
    var c = Counter(n: 0);
    var assign = { n = n + 1; };
    var compound = { n += 10; };
    var method = { c.bump(); };
    assign();
    compound();
    method();
    method();
    if n != 11 { return 1 }
    if c.n != 2 { return 2 }
    0
}
