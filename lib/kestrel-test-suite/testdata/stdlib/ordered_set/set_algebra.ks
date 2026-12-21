// test: execution
// stdlib: true

// Set algebra on OrderedSet keeps the receiver's order, then appends
// the argument's new elements; retain and sort reorder consistently.
module Test

@main
func main() -> Int64 {
    let a: OrderedSet[Int64] = [3, 2, 1];
    let b: OrderedSet[Int64] = [4, 1, 3];

    let u = a.union(b).toArray();
    if u.count != 4 or u(0) != 3 or u(2) != 1 or u(3) != 4 { return 1; }

    let i = a.intersection(b).toArray();
    if i.count != 2 or i(0) != 3 or i(1) != 1 { return 2; }

    let d = a.difference(b).toArray();
    if d.count != 1 or d(0) != 2 { return 3; }

    let small: OrderedSet[Int64] = [1, 3];
    if not small.isSubset(of: a) { return 4; }
    if small.isSubset(of: [1, 2]) { return 5; }

    var c: OrderedSet[Int64] = [5, 4, 3, 2, 1];
    c.retain(where: { it % 2 == 1 });
    if c.toArray().count != 3 or c.element(at: 1) != 3 { return 6; }
    if c.index(of: 1) != .Some(2) { return 7; }

    c.sort(by: { (x, y) in x < y });
    if c.element(at: 0) != 1 or c.index(of: 5) != .Some(2) { return 8; }

    // Copies are independent.
    var e = a;
    e.insert(99);
    if a.contains(99) or not e.contains(99) { return 9; }
    0
}
