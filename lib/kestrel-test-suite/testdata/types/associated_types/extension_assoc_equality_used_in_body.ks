// test: execution
// stdlib: true
// expect-exit: 0

// `extend Bag where Item = Int64`: the body may use `Item` as an `Int64`.
module Test

protocol Bag {
    type Item
    func one() -> Item
}
extend Bag where Item = Int64 { func plus() -> Int64 { self.one() + 1 } }
struct B: Bag {
    type Item = Int64
    func one() -> Int64 { 20 }
}

@main
func main() -> Int64 {
    if B().plus() != 21 { return 1 }
    0
}
