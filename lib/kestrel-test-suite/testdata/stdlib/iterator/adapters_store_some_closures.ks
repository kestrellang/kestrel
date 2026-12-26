// test: execution
// stdlib: true
// expect-exit: 0

// The lazy adapters are generic over their closure (`MapIterator[I, U, F]`),
// so a literal is stored unboxed and called statically. Trailing closures
// fill their labeled closure parameters as before.
module Test
import std.numeric.Int64

@main
func main() -> Int64 {
    let xs = [1, 2, 3, 4, 5, 6];
    let k = 2;
    if xs.iter().filter { it % k == 0 }.count() != 3 { return 1; }
    let fm = xs.iter().filterMap { if it > 3 { .Some(it * 10) } else { .None } }.collect();
    if fm.count != 3 { return 2; }
    let opts: [Int64?] = [.Some(1), .None, .Some(3)];
    if opts.iter().compactMap().collect().count != 2 { return 3; }
    if xs.iter().takeWhile { it < 4 }.count() != 3 { return 4; }
    if xs.iter().skipWhile { it < 4 }.count() != 3 { return 5; }
    if xs.iter().flatMap { [it, it].iter() }.count() != 12 { return 6; }
    let sc = xs.iter().scan(from: 0, by: { (acc, x) in acc + x }).collect();
    if sc(5) != 21 { return 7; }
    var seen = 0;
    for _ in xs.iter().inspect { seen += it } { }
    if xs.iter().intersperseWith { 0 }.count() != 11 { return 8; }
    if xs.iter().map { it + 1 }.filter { it > 3 }.map { it * k }.sum() != 44 { return 9; }
    0
}
