// test: diagnostics
// stdlib: true

// `[Self]` needs `Self: Copyable`. A protocol requirement can't know whether
// that holds, so it is checked in the signature of each type that conforms.
module Test

protocol Grouped {
    func group() -> [Self]
}

struct Copied: Grouped {
    func group() -> [Copied] { [self] }
}

struct Unique: not Copyable, Grouped {
    func group() -> [Unique] { [] } // ERROR(E107)
}

struct NC { var x: Int64 }
struct Sorted[T] where T: Comparable { var items: Array[T] }
protocol Concrete {
    func sorted() -> Sorted[NC] // ERROR(E107)
}
