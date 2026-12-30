// test: execution
// stdlib: true
// expect-exit: 0

// An alias that gives a generic type its arguments keeps them for an enum
// case and a static property named through it.

module Test
enum Choice[A, B] {
    case left(A)
    case right(B)
}
struct Pair[K, V] {
    static var tag: Int64 { 5 }
}
type Pick = Choice[Int64, String];
type Entry = Pair[Int64, String];
@main
func main() -> Int64 {
    let c = Pick.left(3);
    if Entry.tag != 5 { return 1; }
    match c {
        .left(n) => { if n != 3 { return 2; } },
        .right(_) => { return 3; },
    }
    0
}
