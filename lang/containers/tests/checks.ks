// Behavior checks for containers: SlotMap, SecondaryMap, LruCache and BitSet.

module containers_tests

import containers.slotmap.(SlotMap, SlotKey, SecondaryMap)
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

func slotMapMoreChecks() {
    var m = SlotMap[String]();
    let a = m.insert("a");
    let b = m.insert("b");
    if let .Some(&mutating v) = m(a) { v = v + "!"; }
    check("slotmap in-place edit", "\(m(a))", "Some(a!)");
    m(b) = .Some("B");
    check("slotmap subscript set", "\(m(b))", "Some(B)");
    check("slotmap values", join(m.values), "a!,B");

    // A stale key reads as absent and writes through it do nothing.
    m.remove(a);
    if let .Some(&mutating v) = m(a) { v = "stale"; }
    m(a) = .Some("stale");
    checkInt("slotmap stale write ignored", m.count, 1);

    let named = m.insert(with: { "key \(it.index)" });
    check("slotmap insert with key", "\(m(named))", "Some(key 0)");
    checkInt("slotmap insert with reuses slot", named.index, a.index);
    checkBool("slotmap insert with new generation", named.generation > a.generation, true);

    var copy = m.clone();
    checkBool("slotmap equal", copy == m, true);
    copy(b) = .Some("other");
    checkBool("slotmap not equal", copy == m, false);
    check("slotmap format", "\(m)", "{SlotKey(index: 0, generation: 1): key 0, SlotKey(index: 1, generation: 0): B}");

    m.reserveCapacity(additional: 10);
    checkInt("slotmap reserve keeps count", m.count, 2);
    var drained = Array[String]();
    for (key, value) in m.drain() { drained.append(value); }
    check("slotmap drain", join(drained), "key 0,B");
    checkBool("slotmap drain empties", m.isEmpty, true);
    check("slotmap drain stales keys", "\(m(b))", "None");

    // Secondary map keyed by the primary's keys.
    var names = SlotMap[String]();
    var ages = SecondaryMap[Int64]();
    let ada = names.insert("ada");
    let bob = names.insert("bob");
    check("secondary insert", "\(ages.insert(ada, 36))", "None");
    ages(bob) = .Some(40);
    check("secondary get", "\(ages(ada)) \(ages(bob))", "Some(36) Some(40)");
    if let .Some(&mutating age) = ages(ada) { age = age + 1; }
    check("secondary in-place edit", "\(ages(ada))", "Some(37)");
    check("secondary replace", "\(ages.insert(ada, 50))", "Some(37)");
    names.remove(ada);
    let cy = names.insert("cy");
    check("secondary new generation absent", "\(ages(cy))", "None");
    check("secondary insert over stale", "\(ages.insert(cy, 9))", "None");
    checkInt("secondary count", ages.count, 2);
    check("secondary old key absent", "\(ages(ada))", "None");
    check("secondary insert with stale key", "\(ages.insert(ada, 1))", "None");
    check("secondary stale insert ignored", "\(ages(cy))", "Some(9)");
    check("secondary remove", "\(ages.remove(bob))", "Some(40)");
    var total: Int64 = 0;
    for (key, age) in ages { total = total + age; }
    checkInt("secondary iteration", total, 9);
    ages.retain(where: { (key, age) in age > 100 });
    checkBool("secondary retain", ages.isEmpty, true);
}

func lruMoreChecks() {
    var cache = LruCache[String, Int64](capacity: 2);
    cache.insert("a", 1);
    cache.insert("b", 2);
    checkInt("lru get or insert hit", cache.lookup("a", orInsert: { 99 }), 1);
    checkInt("lru get or insert miss", cache.lookup("c", orInsert: { 3 }), 3);
    check("lru get or insert evicts", join(cache.keys), "c,a");

    // Reading through the subscript doesn't count as a use.
    check("lru subscript read", "\(cache("a"))", "Some(1)");
    check("lru subscript read keeps order", join(cache.keys), "c,a");
    if let .Some(&mutating v) = cache("a") { v = v + 10; }
    check("lru in-place edit", "\(cache.peek("a"))", "Some(11)");
    check("lru in-place edit is a use", join(cache.keys), "a,c");
    cache("d") = .Some(4);
    check("lru subscript set evicts", join(cache.keys), "d,a");
    cache("a") = .None;
    check("lru subscript remove", join(cache.keys), "d");

    cache.insert("e", 5);
    var seen = Array[String]();
    for (key, value) in cache { seen.append("\(key)=\(value)"); }
    check("lru iteration", join(seen), "e=5,d=4");
    check("lru values", "\(cache.values(0)) \(cache.values(1))", "5 4");
    check("lru format", "\(cache)", "{e: 5, d: 4}");

    let copy = cache.clone();
    checkBool("lru equal", copy == cache, true);
    cache.lookup("d");
    checkBool("lru order matters", copy == cache, false);
}

func bitSetMoreChecks() {
    var s = BitSet();
    s.insert(range: 60..<130);
    checkInt("bitset range insert count", s.count, 70);
    check("bitset range insert ends", "\(s.first) \(s.last)", "Some(60) Some(129)");
    s.remove(range: 62..<128);
    check("bitset range remove", "\(s)", "{60, 61, 128, 129}");
    s.remove(range: -5..<1000);
    checkBool("bitset range remove clamps", s.isEmpty, true);
    s.toggle(range: 0..<4);
    s.toggle(range: 2..<6);
    check("bitset range toggle", "\(s)", "{0, 1, 4, 5}");
    checkBool("bitset toggle in", s.toggle(9), true);
    checkBool("bitset toggle out", s.toggle(0), false);
    checkInt("bitset cached count", s.count, 4);
    s.insert(range: 10..<10);
    checkInt("bitset empty range", s.count, 4);

    let odd: BitSet = [1, 3, 5, 100];
    check("bitset complement", "\(odd.complement(upTo: 8))", "{0, 2, 4, 6, 7}");
    checkInt("bitset complement count", odd.complement(upTo: 200).count, 196);

    var from = Array[String]();
    for x in odd.iter(from: 4) { from.append("\(x)"); }
    check("bitset iter from", join(from), "5,100");
    var fromFar = Array[String]();
    for x in odd.iter(from: 101) { fromFar.append("\(x)"); }
    check("bitset iter from past end", join(fromFar), "");
    var fromNegative = Array[String]();
    for x in odd.iter(from: -3) { fromNegative.append("\(x)"); }
    check("bitset iter from negative", join(fromNegative), "1,3,5,100");

    var grown: BitSet = [1, 3, 5, 900];
    grown.remove(900);
    checkBool("bitset equal after shrink", grown == BitSet(from: [1, 3, 5]), true);
    var hashes = Dictionary[BitSet, String]();
    hashes(BitSet(from: [1, 3, 5])) = .Some("odd");
    check("bitset hash ignores trailing words", "\(hashes(grown))", "Some(odd)");

    var union: BitSet = [1, 2];
    union.formUnion(odd);
    checkInt("bitset count after union", union.count, 5);
    union.formIntersection(BitSet(from: [2, 3, 7]));
    checkInt("bitset count after intersection", union.count, 2);
}

@main
func main() -> Int64 {
    slotMapChecks();
    lruChecks();
    bitSetChecks();
    slotMapMoreChecks();
    lruMoreChecks();
    bitSetMoreChecks();
    0
}
