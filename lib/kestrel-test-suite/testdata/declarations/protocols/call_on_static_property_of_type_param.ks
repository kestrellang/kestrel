// test: execution
// stdlib: true
// expect-exit: 0

// `C.order.doubled()` calls a method on what the static property holds; `order`
// is not a type to call a static method on.

module Test

struct Modulus {
    var n: Int64

    func doubled() -> Int64 { self.n * 2 }
}

protocol Curve {
    static var order: Modulus { get }
}

struct Small: Curve {
    static var order: Modulus { Modulus(n: 4) }
}

func direct[C]() -> Int64 where C: Curve { C.order.doubled() }

struct Point[C] where C: Curve {
    func order() -> Int64 { C.order.doubled() }
}

@main
func main() -> Int64 {
    if direct[Small]() != 8 { return 1; }
    if Point[Small]().order() != 8 { return 2; }
    0
}
