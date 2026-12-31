// test: execution
// stdlib: true
// expect-stdout: Some(3)\nSome(3)\n
//
// `Self.Elem` in a protocol's own requirement names the associated type, as
// the bare `Elem` does. It used to fail with E476 "failed at 'Self'".
module Test

protocol Stack {
    type Elem
    mutating func push(x: Self.Elem)
    func top() -> Self.Elem?
}

struct IntStack: Stack {
    type Elem = Int64
    var xs: [Int64]
    mutating func push(x: Int64) { self.xs.append(x); }
    func top() -> Int64? { self.xs.last.map { it } }
}

func peek[S](s: S) -> S.Elem? where S: Stack { s.top() }

@main
func main() -> Int64 {
    var s = IntStack(xs: []);
    s.push(3);
    println(s.top());
    println(peek(s));
    0
}
