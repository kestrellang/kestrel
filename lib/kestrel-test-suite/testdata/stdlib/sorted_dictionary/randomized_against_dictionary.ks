// test: execution
// stdlib: true
// backends: cranelift,llvm

// Drives SortedDictionary through a long pseudo-random mix of inserts and
// removes over a small key space, so nodes split, borrow and merge at
// every level, and checks it against Dictionary after each phase: same
// entries, strictly ascending iteration, and matching return values.
module Test

func check(d: SortedDictionary[Int64, Int64], r: [Int64: Int64]) -> Int64 {
    if d.count != r.count { return 1; }
    var previous: Int64 = -1;
    var seen: Int64 = 0;
    for (k, v) in d {
        if k <= previous { return 2; }
        previous = k;
        seen = seen + 1;
        if r(k) != .Some(v) { return 3; }
    }
    if seen != r.count { return 4; }
    for (k, v) in r {
        if d(k) != .Some(v) { return 5; }
    }
    0
}

@main
func main() -> Int64 {
    var d = SortedDictionary[Int64, Int64]();
    var r: [Int64: Int64] = [:];
    var seed: Int64 = 12345;
    for step in 0..<20000 {
        seed = (seed * 1103515245 + 12345) % 2147483648;
        let key = seed % 1500;
        // 60% inserts, 40% removes: the tree grows, then churns.
        if (seed / 1500) % 10 < 6 {
            if d.insert(key, step) != r.insert(key, step) { return 10; }
        } else {
            if d.remove(key) != r.remove(key) { return 11; }
        }
        if step % 2500 == 0 {
            let c = check(d, r);
            if c != 0 { return 20 + c; }
        }
    }
    let c = check(d, r);
    if c != 0 { return 30 + c; }

    // Draining from the front must yield every key in ascending order
    // and leave the tree empty.
    var previous: Int64 = -1;
    while let .Some(entry) = d.popFirst() {
        if entry.0 <= previous { return 40; }
        previous = entry.0;
    }
    if not d.isEmpty { return 41; }
    if d.first.isSome() { return 42; }

    // The tree is reusable after being emptied.
    d.insert(7, 7);
    if d(7) != .Some(7) or d.count != 1 { return 43; }
    0
}
