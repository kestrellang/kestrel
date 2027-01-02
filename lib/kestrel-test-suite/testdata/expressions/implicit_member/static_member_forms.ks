// test: execution
// stdlib: true
// expect-exit: 0
// expect-stdout: 1 2\n1 11\n1 10\n5 6\n7 8\n4 0\nz
//
// Every static member `.name` can reach: plain and generic functions, skipped
// defaults (an internal compiler error before), stored statics (also one
// before), computed statics, and a requirement on a type parameter.
module Test

protocol Make { static func from(value: Int64) -> Self }

struct Big: Make {
    var a: Int64
    var b: Int64

    static let stored: Big = Big(a: 5, b: 6)
    static var computed: Big { Big(a: 7, b: 8) }
    static func from(value: Int64) -> Big { Big(a: value, b: 0) }
    static func make(x x: Int64, y y: Int64) -> Big { Big(a: x, b: y) }
    static func defaults(x x: Int64, y y: Int64 = 9, z z: Int64 = 1) -> Big {
        Big(a: x, b: y + z)
    }
}

struct Box[T] {
    var v: T
    static func convert[U](v v: T, to u: U) -> Box[U] { Box[U](v: u) }
}

func show(big: Big) { println("\(big.a) \(big.b)") }
func generic[T](value: Int64) -> T where T: Make { .from(value) }

@main
func main() -> Int64 {
    show(.make(x: 1, y: 2));
    show(.defaults(x: 1, z: 2));
    show(.defaults(x: 1));
    show(.stored);
    show(.computed);
    let g: Big = generic(4);
    show(g);
    let box: Box[String] = .convert(v: "a", to: "z");
    println(box.v);
    0
}
