// test: diagnostics
// stdlib: true

// A function value only lends its argument, so a function that consumes a
// move-only one can't be used as a value.
module Test

struct N: not Copyable { var id: Int64 }
func eat(consuming n: N) -> Int64 { n.id }

func test() {
    let f = eat; // ERROR(E503): a function that consumes a non-copyable `Test.N` cannot be used as a function value
}
