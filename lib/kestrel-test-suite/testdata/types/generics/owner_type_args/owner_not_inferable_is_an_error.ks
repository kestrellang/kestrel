// test: diagnostics
// stdlib: true

module Test

// Bare `Box` is `Box[_]`; when nothing determines `T` it is an inference
// error at the call — never a compiler crash. (It reads the same as a generic
// free function whose `T` nothing determines: E105, cannot infer `T`.)

struct Box[T] {
    static func count() -> Int64 { 1 }
}

func use() -> Int64 {
    Box.count() // ERROR: cannot infer type parameter 'T'
}
