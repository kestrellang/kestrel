// test: execution
// stdlib: true
// expect-stdout: 7\n7\n

// `let x: Int64 = try parse(...)` should fix the generic return `T` from the
// binding's annotation, the same way `let x: Int64 = parse(...).unwrap()`
// does. Today the `try` hides the expected type from the call, so it is E105
// "cannot infer type parameter 'T'". Found while writing quill's
// `extract[T](from:key:)` field helper: every call needs `extract[UInt16](...)`.

module Test

protocol Make {
    static func make(n: Int64) -> Self
}

extend Int64: Make {
    static func make(n: Int64) -> Int64 = n
}

func build[T](n: Int64) -> T throws String where T: Make {
    .Ok(T.make(n))
}

func viaTry() -> Int64 throws String {
    let x: Int64 = try build(7);
    x
}

@main
func main() {
    let direct: Int64 = build(7).unwrap();
    println(direct);
    println(viaTry().unwrap());
}
