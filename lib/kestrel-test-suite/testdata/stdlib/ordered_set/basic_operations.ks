// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-stdout: {b, a, c}\n{b, c, d}\n{3, 1, 2}\n{}\n

// OrderedSet keeps insertion order, ignores re-inserts, closes gaps on
// removal, and supports positional access.
module Test

@main
func main() -> Int64 {
    var s: OrderedSet[String] = ["b", "a"];
    if not s.insert("c") { return 1; }
    if s.insert("a") { return 2; }
    println("\(s)");

    if s.count != 3 { return 3; }
    if not s.contains("a") or s.contains("z") { return 4; }
    if s.index(of: "c") != .Some(2) { return 5; }
    if s.element(at: 0) != "b" { return 6; }
    if s.first != .Some("b") or s.last != .Some("c") { return 7; }

    if s.remove("a") != .Some("a") { return 8; }
    if s.remove("a").isSome() { return 9; }
    if s.index(of: "c") != .Some(1) { return 10; }
    s.insert("d");
    println("\(s)");

    if s.remove(at: 0) != "b" { return 11; }
    if s.popLast() != .Some("d") { return 12; }
    if s.count != 1 { return 13; }

    // Duplicates in the source keep their first position.
    let n = OrderedSet(from: [3, 1, 3, 2, 1]);
    println("\(n)");

    // Equality is order-sensitive; toSet ignores order.
    let x: OrderedSet[Int64] = [1, 2];
    let y: OrderedSet[Int64] = [2, 1];
    if x == y { return 14; }
    if x != x.clone() { return 15; }
    if x.toSet() != y.toSet() { return 16; }

    s.clear();
    println("\(s)");
    0
}
