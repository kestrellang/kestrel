// test: execution
// stdlib: true

// Min/max, nearest-key and range queries on SortedDictionary.
module Test

@main
func main() -> Int64 {
    var d = SortedDictionary[Int64, String]();
    if d.first.isSome() or d.last.isSome() { return 1; }
    if d.entry(atOrAfter: 0).isSome() { return 2; }
    if d.entry(atOrBefore: 0).isSome() { return 3; }

    // Enough keys to build a multi-level tree.
    for i in 0..<100 { d.insert(i * 10, "v\(i)"); }

    if d.first.unwrap().0 != 0 { return 4; }
    if d.last.unwrap().0 != 990 { return 5; }

    if d.entry(atOrAfter: 15).unwrap().0 != 20 { return 6; }
    if d.entry(atOrAfter: 20).unwrap().0 != 20 { return 7; }
    if d.entry(atOrAfter: 991).isSome() { return 8; }
    if d.entry(atOrBefore: 15).unwrap().0 != 10 { return 9; }
    if d.entry(atOrBefore: 990).unwrap().0 != 990 { return 10; }
    if d.entry(atOrBefore: -1).isSome() { return 11; }

    let range = d.entries(from: 245, upTo: 300);
    if range.count != 5 { return 12; }
    if range(0).0 != 250 or range(4).0 != 290 { return 13; }
    if d.entries(from: 300, upTo: 300).count != 0 { return 14; }

    var seen: Int64 = 0;
    var expected: Int64 = 500;
    for (k, v) in d.iter(from: 495) {
        if k != expected { return 15; }
        expected = expected + 10;
        seen = seen + 1;
    }
    if seen != 50 { return 16; }

    if d.popFirst().unwrap().0 != 0 { return 17; }
    if d.popLast().unwrap().0 != 990 { return 18; }
    if d.count != 98 { return 19; }
    0
}
