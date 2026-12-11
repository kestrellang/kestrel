// test: execution
// stdlib: true
// expect-exit: 2

// Subscripting the result of a computed property on a generic struct
// directly (`b.all(0)`) used to crash monomorphization: the mangler was
// handed the struct's unsubstituted type parameter. Binding the property
// to a local first (`let a = b.all; a(0)`) worked. Found while building
// OrderedDictionary, whose `keys` property returns `Array[K]`.
module Test

struct Box[T] {
    var items: [T]
    var all: [T] { self.items }
}

@main
func main() -> Int64 {
    let b = Box[Int64](items: [2, 3]);
    b.all(0)
}
