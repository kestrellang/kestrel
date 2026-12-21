// test: diagnostics
// stdlib: true

module Test

struct Handler[T] {
    var callback: any (T) -> ()
}
