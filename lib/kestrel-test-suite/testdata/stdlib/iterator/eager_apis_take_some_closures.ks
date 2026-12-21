// test: execution
// stdlib: true
// expect-exit: 0

// Eager APIs that take their arguments by value accept `some` closures:
// literals, named functions and captured state that writes back.
module Test
import std.numeric.Int64
struct R: not Copyable { var n: Int64 }
func isBig(x: Int64) -> Bool { x > 2 }
@main
func main() -> Int64 {
    let xs = [1, 2, 3, 4];
    let k = 10;
    if xs.iter().fold(from: 0, by: { (a, x) in a + x * k }) != 100 { return 1; }
    if xs.iter().reduce { (a, b) in a + b } != .Some(10) { return 2; }
    var total = 0;
    xs.iter().forEach { total += it };
    if total != 10 { return 3; }
    if not xs.iter().any(where: isBig) { return 4; }
    if not xs.iter().all { it > 0 } { return 5; }
    if xs.iter().firstIndex { it == 3 } != .Some(2) { return 6; }
    let o: Int64? = .Some(4);
    if o.map { it + k } != .Some(14) { return 7; }
    let r = Optional[R].Some(R(n: 3)).map { it.n * 2 };
    if r != .Some(6) { return 8; }
    let e: Result[Int64, Int64] = .Err(5);
    if e.mapErr { it + 1 }.unwrap(orElse: { it * 2 }) != 12 { return 9; }
    let none: Int64? = .None;
    if none.unwrap(orElse: { k }) != 10 { return 10; }
    0
}
