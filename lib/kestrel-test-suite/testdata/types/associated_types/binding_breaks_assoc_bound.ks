// test: diagnostics
// stdlib: true

// An associated type's own bound is checked when a type conforms.
module Test

struct NE { var x: Int64 }
protocol Bag {
    type Element: Equatable
    func one() -> Element
}
struct Good: Bag {
    type Element = Int64
    func one() -> Int64 { 1 }
}
struct Bad: Bag { // ERROR(E457)
    type Element = NE
    func one() -> NE { NE(x: 1) }
}
