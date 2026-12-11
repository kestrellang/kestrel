// test: execution
// stdlib: true

// Lookup, positional access, removal and equality on OrderedDictionary.
module Test

@main
func main() -> Int64 {
    var d = OrderedDictionary[String, Int64]();
    if not d.isEmpty { return 1; }
    if d.first.isSome() { return 2; }

    if d.insert("a", 1).isSome() { return 3; }
    if d.insert("b", 2).isSome() { return 4; }
    if d.insert("c", 3).isSome() { return 5; }
    if d.insert("b", 20) != .Some(2) { return 6; }
    if d.count != 3 { return 7; }

    if d("b") != .Some(20) { return 8; }
    if d("z").isSome() { return 9; }
    if d("z", default: 7) != 7 { return 10; }
    if not d.contains("c") { return 11; }

    if d.index(of: "c") != .Some(2) { return 12; }
    if d.entry(at: 1).0 != "b" { return 13; }
    if d.first.unwrap().0 != "a" { return 14; }
    if d.last.unwrap().0 != "c" { return 15; }

    // Removing from the front shifts the rest and keeps positions right.
    if d.remove("a") != .Some(1) { return 16; }
    if d.remove("a").isSome() { return 17; }
    if d.index(of: "b") != .Some(0) { return 18; }
    if d.index(of: "c") != .Some(1) { return 19; }

    let keys = d.keys;
    if keys.count != 2 or keys(0) != "b" or keys(1) != "c" { return 20; }
    let values = d.values;
    if values(0) != 20 or values(1) != 3 { return 21; }

    if d.popLast().unwrap().0 != "c" { return 22; }
    if d.contains("c") { return 23; }

    // Equality is order-sensitive.
    let x: OrderedDictionary[String, Int64] = ["p": 1, "q": 2];
    let y: OrderedDictionary[String, Int64] = ["q": 2, "p": 1];
    if x == y { return 24; }
    if x != x.clone() { return 25; }
    if x.toDictionary() != y.toDictionary() { return 26; }

    // retain keeps relative order and rebuilds positions.
    var z: OrderedDictionary[Int64, Int64] = [5: 50, 1: 10, 4: 40, 2: 20];
    z.retain(where: { (k, v) in k % 2 == 0 });
    if z.count != 2 or z.entry(at: 0).0 != 4 or z.index(of: 2) != .Some(1) { return 27; }

    // sort reorders entries and positions together.
    z.insert(3, 30);
    z.sort(by: { (a, b) in a.0 < b.0 });
    if z.entry(at: 0).0 != 2 or z.index(of: 4) != .Some(2) { return 28; }
    0
}
