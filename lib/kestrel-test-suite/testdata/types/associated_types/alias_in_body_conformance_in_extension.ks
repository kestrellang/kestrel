// test: execution
// stdlib: true
// expect-exit: 0

module Test

// The alias in the struct's body is the associated type, even when the
// conformance is declared in an extension.

protocol Named {
    type PublicKey
    func number(of key: PublicKey) -> Int64
}

struct PrivateKey {
    public type PublicKey = Int64
}

extend PrivateKey: Named {
    func number(of key: Int64) -> Int64 { key }
}

func use[K](owner: K, key: K.PublicKey) -> Int64 where K: Named { owner.number(of: key) }

@main
func main() -> Int64 { use(PrivateKey(), 7) - 7 }
