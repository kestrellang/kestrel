// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-stdout: [apple: 1, kiwi: 2, mango: 3]\n[apple: 1, mango: 3]\n[:]\n

// SortedDictionary iterates and formats in ascending key order, whatever
// order the keys were inserted in.
module Test

@main
func main() -> Int64 {
    var d: SortedDictionary[String, Int64] = ["mango": 3, "apple": 1];
    d.insert("kiwi", 2);
    println("\(d)");

    if d.count != 3 { return 1; }
    if d("kiwi") != .Some(2) { return 2; }
    if d("pear").isSome() { return 3; }
    if d("pear", default: 9) != 9 { return 4; }
    if d.insert("kiwi", 20) != .Some(2) { return 5; }
    if d.count != 3 { return 6; }

    let keys = d.keys;
    if keys(0) != "apple" or keys(1) != "kiwi" or keys(2) != "mango" { return 7; }
    let values = d.values;
    if values(1) != 20 { return 8; }

    if d.remove("kiwi") != .Some(20) { return 9; }
    if d.remove("kiwi").isSome() { return 10; }
    println("\(d)");

    d("apple") = .None;
    d("fig") = .Some(5);
    if d.first.unwrap().0 != "fig" { return 11; }

    // Equality ignores insertion order.
    let x: SortedDictionary[Int64, Int64] = [1: 10, 2: 20];
    let y: SortedDictionary[Int64, Int64] = [2: 20, 1: 10];
    if x != y { return 12; }

    var c = x;
    c.insert(3, 30);
    if x.count != 2 or c.count != 3 { return 13; }

    d.clear();
    if not d.isEmpty { return 14; }
    println("\(d)");
    0
}
