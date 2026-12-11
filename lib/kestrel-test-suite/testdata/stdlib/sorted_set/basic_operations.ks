// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-stdout: {10, 15, 20, 30}\n{apple, fig, pear}\n{}\n

// SortedSet keeps elements ascending, drops duplicates, and supports
// nearest-element and range queries.
module Test

@main
func main() -> Int64 {
    var s: SortedSet[Int64] = [30, 10, 20, 10];
    if not s.insert(15) { return 1; }
    if s.insert(15) { return 2; }
    println("\(s)");

    if s.count != 4 { return 3; }
    if not s.contains(20) or s.contains(21) { return 4; }
    if s.first != .Some(10) or s.last != .Some(30) { return 5; }
    if s.element(atOrAfter: 16) != .Some(20) { return 6; }
    if s.element(atOrBefore: 16) != .Some(15) { return 7; }
    if s.element(atOrAfter: 31).isSome() { return 8; }

    let range = s.elements(from: 12, upTo: 30);
    if range.count != 2 or range(0) != 15 or range(1) != 20 { return 9; }

    let all = s.toArray();
    if all.count != 4 or all(0) != 10 or all(3) != 30 { return 10; }

    if s.remove(10) != .Some(10) { return 11; }
    if s.remove(10).isSome() { return 12; }
    if s.popFirst() != .Some(15) { return 13; }
    if s.popLast() != .Some(30) { return 14; }
    if s.count != 1 { return 15; }

    let words = SortedSet(from: ["pear", "apple", "fig", "apple"]);
    println("\(words)");

    s.clear();
    println("\(s)");
    0
}
