// test: execution
// stdlib: true
// expect-exit: 0

// A default argument in a protocol extension that names an associated type
// (`mark: Mark = Mark.fresh()`). The default is evaluated at the call site, but
// its `Mark` is left as a projection on the protocol's `Self` instead of being
// substituted with the conforming type's `Tick`, so the build fails post-mono
// verification ("AssociatedProjection in value") and the call to `fresh` finds
// no conformance. Found while writing `crypto.aead.AEAD.seal`, whose nonce
// default was `Nonce.random()`; it is two overloads there instead.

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
