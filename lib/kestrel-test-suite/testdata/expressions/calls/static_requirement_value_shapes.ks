// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-exit: 0

// A static requirement used as a function value (`T.make`) in every shape a
// thick call passes differently: heap arguments, a `mutating` argument,
// a unit result, a generic requirement, an `escaping` slot, `Self.make` in a
// protocol extension, and inside a closure.
module Test

protocol Ops {
    static func join(a: String, b: String) -> String
    static func bump(mutating n: Int64)
    static func make(n: Int64) -> Self
    static func pick[U](a: U, b: U) -> U
    func value() -> Int64
}

extend Ops {
    static func viaSelf(n: Int64) -> Self {
        let f = Self.make;
        f(n)
    }
}

struct A: Ops {
    var v: Int64
    static func join(a: String, b: String) -> String { a + b }
    static func bump(mutating n: Int64) { n += 5; }
    static func make(n: Int64) -> A { A(v: n * 3) }
    static func pick[U](a: U, b: U) -> U { b }
    func value() -> Int64 { self.v }
}

struct Stored { var f: escaping (Int64) -> Int64 }

func wrap[T](n: Int64) -> Int64 where T: Ops { T.make(n).value() }

func run[T](marker: T) -> Int64 where T: Ops {
    let join = T.join;
    let left = "left-".repeated(3);
    let joined = join(left, "right");
    if joined != "left-left-left-right" { return 1 }
    if left != "left-left-left-" { return 2 }

    let bump: (mutating Int64) -> () = T.bump;
    var n = 1;
    bump(n);
    if n != 6 { return 4 }

    let pick: (String, String) -> String = T.pick;
    if pick("a", "b") != "b" { return 5 }

    if T.viaSelf(4).value() != 12 { return 6 }

    let inner = { (x: Int64) in let g = T.make; g(x).value() };
    if inner(5) != 15 { return 7 }

    let kept: escaping (Int64) -> T = T.make;
    if kept(6).value() != 18 { return 8 }
    0
}

@main
func main() -> Int64 {
    run(A(v: 0))
}
