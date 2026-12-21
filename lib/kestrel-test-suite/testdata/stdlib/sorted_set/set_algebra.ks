// test: execution
// stdlib: true

// Union, intersection, difference, subset and equality on SortedSet.
module Test

@main
func main() -> Int64 {
    let a: SortedSet[Int64] = [1, 2, 3, 4];
    let b: SortedSet[Int64] = [3, 4, 5];

    let u = a.union(b).toArray();
    if u.count != 5 or u(0) != 1 or u(4) != 5 { return 1; }

    let i = a.intersection(b).toArray();
    if i.count != 2 or i(0) != 3 or i(1) != 4 { return 2; }

    let d = a.difference(b).toArray();
    if d.count != 2 or d(0) != 1 or d(1) != 2 { return 3; }

    let small: SortedSet[Int64] = [2, 3];
    if not small.isSubset(of: a) { return 4; }
    if small.isSubset(of: b) { return 5; }

    // Equality ignores the order elements were written in.
    let c: SortedSet[Int64] = [4, 3, 2, 1];
    if a != c { return 6; }
    if a == b { return 7; }

    // Copies are independent.
    var e = a;
    e.insert(99);
    if a.contains(99) or not e.contains(99) { return 8; }
    0
}
