// test: diagnostics
// stdlib: true

// `wrap[Sq]` and `wrap[Ci]` return different hidden types. Treating them as
// one let a value of the second be stored in a variable of the first, and its
// bytes were read with the wrong methods.
module Test

protocol Shape { func area() -> Int64 }
struct Sq: Shape { var s: Int64  func area() -> Int64 { self.s } }
struct Ci: Shape { var n: String  func area() -> Int64 { self.n.bytes.count } }

func wrap[T](x: T) -> some Shape where T: Shape { x }

func test() {
    var z = wrap(Sq(s: 3));
    z = wrap(Sq(s: 4));
    z = wrap(Ci(n: "abcd")); // ERROR(E109)
}
