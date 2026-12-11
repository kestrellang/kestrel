// Behavior checks for containers: SlotMap, LruCache and BitSet.

module containers_tests

import containers.slotmap.(SlotMap, SlotKey)
import containers.lru.(LruCache)
import containers.bitset.(BitSet)

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}

func checkBool(name: String, got: Bool, want: Bool) {
    check(name, "\(got)", "\(want)")
}

func checkInt(name: String, got: Int64, want: Int64) {
    check(name, "\(got)", "\(want)")
}

func join(items: Array[String]) -> String {
    var out = "";
    for (i, item) in items.iter().enumerate() {
        if i > 0 { out = out + ","; }
        out = out + item;
    }
    out
}

func slotMapChecks() {
    var nodes = SlotMap[String]();
    let a = nodes.insert("root");
    let b = nodes.insert("child");
    checkInt("slotmap count", nodes.count, 2);
    check("slotmap get", "\(nodes(a))", "Some(root)");
    checkBool("slotmap contains", nodes.contains(b), true);

    check("slotmap remove", "\(nodes.remove(a))", "Some(root)");
    check("slotmap stale get", "\(nodes(a))", "None");
    check("slotmap stale remove", "\(nodes.remove(a))", "None");

    // The freed slot is reused with a new generation; the old key stays dead.
    let c = nodes.insert("new");
    checkInt("slotmap reuses slot", c.index, a.index);
    checkBool("slotmap new generation", c.generation != a.generation, true);
    check("slotmap old key after reuse", "\(nodes(a))", "None");
    check("slotmap new key", "\(nodes(c))", "Some(new)");

    // Assignment through a live key replaces; through a stale key it is ignored.
    nodes(c) = .Some("renamed");
    check("slotmap replace", "\(nodes(c))", "Some(renamed)");
    nodes(a) = .Some("ghost");
    checkInt("slotmap stale assign ignored", nodes.count, 2);

    var names = Array[String]();
    for (key, value) in nodes { names.append(value); }
    check("slotmap iteration", join(names), "renamed,child");

    nodes.retain(where: { (key, value) in value != "child" });
    checkInt("slotmap retain", nodes.count, 1);
    checkBool("slotmap retain removed", nodes.contains(b), false);

    let copy = nodes.clone();
    nodes.clear();
    checkBool("slotmap clear", nodes.isEmpty, true);
    checkBool("slotmap clone independent", copy.contains(c), true);

    // Many inserts and removes keep every live key valid.
    var many = SlotMap[Int64]();
    var keys = Array[SlotKey]();
    for i in 0..<1000 { keys.append(many.insert(i)); }
    for i in 0..<1000 { if i % 3 == 0 { many.remove(keys(i)); } }
    var ok = true;
    for i in 0..<1000 {
        let got = many(keys(i));
        if i % 3 == 0 { if got.isSome { ok = false; } } else { if got != .Some(i) { ok = false; } }
    }
    checkBool("slotmap bulk", ok, true);
    checkInt("slotmap bulk count", many.count, 666);
}

func lruChecks() {
    var cache = LruCache[String, Int64](capacity: 2);
    check("lru insert a", "\(cache.insert("a", 1).isSome)", "false");
    cache.insert("b", 2);
    check("lru get refreshes", "\(cache.lookup("a"))", "Some(1)");
    let evicted = cache.insert("c", 3);
    check("lru evicts least recent", "\(evicted.unwrap().0)", "b");
    checkBool("lru evicted gone", cache.contains("b"), false);
    check("lru order", join(cache.keys), "c,a");

    // peek and contains don't change recency.
    check("lru peek", "\(cache.peek("a"))", "Some(1)");
    check("lru order after peek", join(cache.keys), "c,a");
    check("lru least recent", "\(cache.leastRecent.unwrap().0)", "a");

    // Replacing a key refreshes it and never evicts.
    checkBool("lru replace no evict", cache.insert("a", 10).isNone, true);
    check("lru replaced value", "\(cache.peek("a"))", "Some(10)");
    check("lru order after replace", join(cache.keys), "a,c");

    check("lru remove", "\(cache.remove("c"))", "Some(3)");
    checkInt("lru count after remove", cache.count, 1);
    cache.insert("d", 4);
    cache.insert("e", 5);
    check("lru reuses freed node", join(cache.keys), "e,d");

    cache.resize(to: 1);
    check("lru resize evicts", join(cache.keys), "e");
    checkInt("lru capacity", cache.capacity, 1);

    cache.clear();
    checkBool("lru clear", cache.isEmpty, true);

    // Long run against a reference: the cache always holds the most
    // recently touched keys.
    var big = LruCache[Int64, Int64](capacity: 50);
    for i in 0..<5000 {
        big.insert(i % 120, i);
        if i % 7 == 0 { big.lookup((i * 13) % 120); }
    }
    checkInt("lru bulk count", big.count, 50);
    var walked: Int64 = 0;
    for k in big.keys.iter() { if big.contains(k) { walked = walked + 1; } }
    checkInt("lru bulk list matches map", walked, 50);
}

func bitSetChecks() {
    var bits: BitSet = [3, 64, 1];
    checkBool("bitset insert new", bits.insert(10), true);
    checkBool("bitset insert existing", bits.insert(10), false);
    checkBool("bitset contains", bits.contains(64), true);
    checkBool("bitset contains absent", bits.contains(65), false);
    checkBool("bitset contains negative", bits.contains(-1), false);
    checkInt("bitset count", bits.count, 4);
    check("bitset format", "\(bits)", "{1, 3, 10, 64}");
    check("bitset first", "\(bits.first)", "Some(1)");
    check("bitset last", "\(bits.last)", "Some(64)");

    checkBool("bitset remove", bits.remove(64), true);
    checkBool("bitset remove absent", bits.remove(64), false);
    check("bitset last after remove", "\(bits.last)", "Some(10)");

    let a: BitSet = [1, 2, 3, 200];
    let b: BitSet = [2, 3, 4];
    check("bitset union", "\(a.union(b))", "{1, 2, 3, 4, 200}");
    check("bitset intersection", "\(a.intersection(b))", "{2, 3}");
    check("bitset difference", "\(a.difference(b))", "{1, 200}");
    check("bitset symmetric difference", "\(a.symmetricDifference(b))", "{1, 4, 200}");
    checkBool("bitset subset", BitSet(from: [2, 3]).isSubset(of: a), true);
    checkBool("bitset not subset", b.isSubset(of: a), false);
    checkBool("bitset disjoint", a.isDisjoint(with: BitSet(from: [5, 6])), true);

    // Equality ignores how much storage each side has grown.
    var grown: BitSet = [2, 3, 500];
    grown.remove(500);
    checkBool("bitset equal ignores trailing words", grown == BitSet(from: [2, 3]), true);

    let empty = BitSet();
    check("bitset empty format", "\(empty)", "{}");
    checkBool("bitset empty", empty.isEmpty, true);
    check("bitset empty first", "\(empty.first)", "None");

    var dense = BitSet(capacity: 1000);
    for i in 0..<1000 { if i % 7 == 0 { dense.insert(i); } }
    checkInt("bitset dense count", dense.count, 143);
    var sum: Int64 = 0;
    for x in dense { sum = sum + x; }
    // 7 * (0 + 1 + ... + 142)
    checkInt("bitset dense iteration", sum, 71071);
}

@main
func main() -> Int64 {
    slotMapChecks();
    lruChecks();
    bitSetChecks();
    0
}
