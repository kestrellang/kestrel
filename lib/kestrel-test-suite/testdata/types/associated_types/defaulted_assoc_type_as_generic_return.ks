// test: execution
// stdlib: true
// expect-exit: 0

// `Q.Output` in a generic signature uses the protocol's default when the
// conformer doesn't bind it. It used to reach the mangler unresolved and panic.
module Test

protocol Maker {
    type Output = Int64
    func make() -> Output
}
struct S: Maker { func make() -> Int64 { 4 } }

func run[Q](q: Q) -> Q.Output where Q: Maker { q.make() }

@main
func main() -> Int64 {
    if run(S()) != 4 { return 1 }
    0
}
