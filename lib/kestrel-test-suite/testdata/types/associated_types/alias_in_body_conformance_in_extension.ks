// test: diagnostics
// stdlib: true

module Test

// An unqualified alias binds the associated types of the protocols its own
// block declares. `PrivateKey`'s body declares none, so its `PublicKey`
// binds nothing, and the conformance in the extension is missing one. The
// fix is to move the alias into the extension or write
// `type Named.PublicKey = Int64` in the body.

protocol Named {
    type PublicKey
    func number(of key: PublicKey) -> Int64
}

struct PrivateKey {
    public type PublicKey = Int64
}

extend PrivateKey: Named { // ERROR(E455)
    func number(of key: Int64) -> Int64 { key }
}

@main
func main() -> Int64 { 0 }
