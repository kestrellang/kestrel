// test: execution
// stdlib: true
// expect-exit: 0

// A default argument in a protocol extension that names an associated type
// (`mark: Mark = Mark.fresh()`). It is evaluated at the call site, where
// `Mark` is the conforming type's `Tick`.

module Test

protocol Stamp {
    static func fresh() -> Self
}

struct Tick: Stamp {
    var n: Int64

    static func fresh() -> Tick { Tick(n: 7) }
}

protocol Sealer {
    type Mark: Stamp

    static func apply(mark: Mark) -> Int64
}

extend Sealer {
    static func seal(mark mark: Mark = Mark.fresh()) -> Int64 { Self.apply(mark) }
}

struct Wax: Sealer {
    type Mark = Tick

    static func apply(mark: Tick) -> Int64 { mark.n }
}

@main
func main() -> Int64 {
    if Wax.seal() != 7 { return 1; }
    if Wax.seal(mark: Tick(n: 9)) != 9 { return 2; }
    0
}
