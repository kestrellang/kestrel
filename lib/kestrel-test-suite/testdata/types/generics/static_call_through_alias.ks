// test: execution
// stdlib: true
// expect-exit: 0

module Test

// An alias that gives a generic type its arguments keeps them for a static
// call.

struct Pair[K, V] {
    static func make(key: K, value: V) -> Int64 { 7 }
    static func number() -> Int64 { 8 }
}

type Entry = Pair[Int64, String];

@main
func main() -> Int64 {
    if Entry.make(1, "one") != 7 { return 1; }
    if Entry.number() != 8 { return 2; }
    0
}
