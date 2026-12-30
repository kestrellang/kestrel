// test: execution
// stdlib: true
// expect-exit: 0

module Test

// A qualified alias names its protocol, so it binds wherever it sits: the
// body's `type Named.PublicKey` serves the conformance in the extension.

protocol Named {
    type PublicKey
    func number(of key: PublicKey) -> Int64
}

struct PrivateKey {
    type Named.PublicKey = Int64
}

extend PrivateKey: Named {
    func number(of key: Int64) -> Int64 { key }
}

func use[K](owner: K, key: K.PublicKey) -> Int64 where K: Named { owner.number(of: key) }

@main
func main() -> Int64 { use(PrivateKey(), 7) - 7 }
