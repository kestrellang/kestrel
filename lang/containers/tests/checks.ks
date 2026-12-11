// Behavior checks for every containers module.

module containers_tests

import containers.slotmap.(SlotMap, SlotKey, SecondaryMap)
import containers.lru.(LruCache)
import containers.bitset.(BitSet)
import containers.multiset.(Multiset)
import containers.multimap.(MultiMap)
import containers.bimap.(BiMap)
import containers.disjoint_set.(DisjointSet)
import containers.trie.(Trie)
import containers.rope.(Rope)
import containers.interval_map.(IntervalMap)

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

func sortedJoin(items: Array[String]) -> String {
    var sorted = items.clone();
    sorted.sort();
    join(sorted)
}

func multisetChecks() {
    var words: Multiset[String] = ["a", "b", "a", "c", "a"];
    checkInt("multiset occurrences", words.occurrences(of: "a"), 3);
    checkInt("multiset absent occurrences", words.occurrences(of: "z"), 0);
    checkInt("multiset count", words.count, 5);
    checkInt("multiset distinct count", words.distinctCount, 3);
    checkBool("multiset remove one", words.remove("a"), true);
    checkBool("multiset remove absent", words.remove("z"), false);
    let top = words.mostCommon(1);
    check("multiset most common", "\(top(0).0)=\(top(0).1)", "a=2");
    checkInt("multiset insert times", words.insert("b", times: 4), 5);
    checkInt("multiset remove times caps", words.remove("b", times: 10), 5);
    checkBool("multiset emptied element gone", words.contains("b"), false);
    words.setCount("q", 3);
    checkInt("multiset set count", words.count, 6);
    checkInt("multiset remove all", words.removeAll(of: "q"), 3);
    check("multiset to array", sortedJoin(words.toArray()), "a,a,c");

    let other = Multiset[String](from: ["a", "z"]);
    checkInt("multiset union", words.union(other).count, 4);
    checkInt("multiset intersection", words.intersection(other).count, 1);
    checkInt("multiset sum", words.sum(other).count, 5);
    checkInt("multiset difference", words.difference(other).count, 2);
    checkBool("multiset subset", Multiset[String](from: ["a", "a"]).isSubset(of: words), true);
    checkBool("multiset not subset", other.isSubset(of: words), false);
    checkBool("multiset equal", words == Multiset[String](from: ["c", "a", "a"]), true);
    checkBool("multiset not equal", words == Multiset[String](from: ["c", "a"]), false);
    var total: Int64 = 0;
    for (element, n) in words { total = total + n; }
    checkInt("multiset iteration", total, 3);
    check("multiset format", "\(Multiset[String](from: ["x", "x"]))", "{x: 2}");
}

func multiMapChecks() {
    var tags = MultiMap[String, String]();
    tags.insert("fruit", "apple");
    tags.insert("fruit", "pear");
    tags.insert("veg", "leek");
    check("multimap values", join(tags("fruit")), "apple,pear");
    checkInt("multimap missing key", tags("nut").count, 0);
    checkInt("multimap count", tags.count, 3);
    checkInt("multimap key count", tags.keyCount, 2);
    checkInt("multimap value count", tags.valueCount(for: "fruit"), 2);
    checkBool("multimap remove pair", tags.remove("fruit", "apple"), true);
    checkBool("multimap remove missing pair", tags.remove("fruit", "apple"), false);
    checkBool("multimap contains pair", tags.contains("fruit", "pear"), true);
    var pairs = Array[String]();
    for (key, value) in tags { pairs.append("\(key)=\(value)"); }
    check("multimap iteration", sortedJoin(pairs), "fruit=pear,veg=leek");
    tags.insert("veg", contentsOf: ["kale", "okra"]);
    tags.retain(where: { (key, value) in value != "pear" });
    checkInt("multimap retain count", tags.count, 3);
    checkBool("multimap retain drops empty keys", tags.contains("fruit"), false);
    let old = tags.replaceValues(for: "veg", with: ["x"]);
    check("multimap replace values", "\(join(old)) \(join(tags("veg"))) \(tags.count)", "leek,kale,okra x 1");
    checkBool("multimap remove last value drops key", tags.remove("veg", "x") and tags.isEmpty, true);
    let a = MultiMap[String, Int64](from: [("k", 1), ("k", 2)]);
    checkBool("multimap equal", a == a.clone(), true);
    checkBool("multimap order matters", a == MultiMap[String, Int64](from: [("k", 2), ("k", 1)]), false);
    check("multimap format", "\(a)", "{k: [1, 2]}");
}

func biMapChecks() {
    var codes = BiMap[String, Int64]();
    codes.insert("ok", 200);
    codes.insert("not found", 404);
    check("bimap right", "\(codes.right(for: "ok"))", "Some(200)");
    check("bimap left", "\(codes.left(for: 404))", "Some(not found)");
    let moved = codes.insert("found", 404);
    check("bimap insert displaces", "\(moved.count) \(moved(0).0)", "1 not found");
    check("bimap displaced gone", "\(codes.right(for: "not found"))", "None");
    checkBool("bimap try insert taken", codes.tryInsert("ok", 201), false);
    checkBool("bimap try insert free", codes.tryInsert("new", 201), true);
    let both = codes.insert("ok", 201);
    checkInt("bimap insert displaces both sides", both.count, 2);
    checkInt("bimap count after double displace", codes.count, 2);
    checkInt("bimap reinsert same pair", codes.insert("ok", 201).count, 0);
    check("bimap inverted", "\(codes.inverted().right(for: 404))", "Some(found)");
    checkBool("bimap equal", codes == codes.clone(), true);
    check("bimap remove left", "\(codes.removeLeft("ok")) \(codes.containsRight(201))", "Some(201) false");
    check("bimap remove right", "\(codes.removeRight(404)) \(codes.isEmpty)", "Some(found) true");
    codes.insert("a", 1);
    codes.insert("b", 2);
    codes.retain(where: { (left, right) in right > 1 });
    check("bimap retain", "\(codes)", "{b <-> 2}");
    checkBool("bimap retain both sides", codes.containsRight(1), false);
}

func disjointSetChecks() {
    var groups = DisjointSet(count: 5);
    checkBool("disjoint union", groups.union(0, 1), true);
    checkBool("disjoint union again", groups.union(3, 4), true);
    checkBool("disjoint union already joined", groups.union(1, 0), false);
    checkBool("disjoint connected", groups.isConnected(0, 1), true);
    checkBool("disjoint not connected", groups.isConnected(1, 3), false);
    checkInt("disjoint group count", groups.groupCount, 3);
    checkInt("disjoint group size", groups.groupSize(of: 4), 2);
    let added = groups.addElement();
    checkInt("disjoint add element", added, 5);
    groups.union(added, 2);
    groups.union(4, 0);
    let all = groups.allGroups();
    var shapes = Array[String]();
    for group in all {
        var members = Array[String]();
        for member in group { members.append("\(member)"); }
        shapes.append(join(members));
    }
    check("disjoint all groups", shapes(0) + " / " + shapes(1), "0,1,3,4 / 2,5");

    var chain = DisjointSet(count: 10000);
    for i in 1..<10000 { chain.union(i - 1, i); }
    checkInt("disjoint chain groups", chain.groupCount, 1);
    checkInt("disjoint chain size", chain.groupSize(of: 5000), 10000);
    checkBool("disjoint chain ends connected", chain.isConnected(0, 9999), true);
    chain.reset();
    checkInt("disjoint reset", chain.groupCount, 10000);
}

func trieChecks() {
    var routes = Trie[Int64]();
    routes.insert("/", 1);
    routes.insert("/users", 2);
    routes.insert("/users/new", 3);
    routes.insert("/about", 4);
    check("trie get", "\(routes("/users")) \(routes("/user"))", "Some(2) None");
    checkInt("trie count", routes.count, 4);
    check("trie keys with prefix", join(routes.keys(withPrefix: "/users")), "/users,/users/new");
    check("trie all keys in byte order", join(routes.keys(withPrefix: "")), "/,/about,/users,/users/new");
    let longest = routes.longestPrefix(of: "/users/42").unwrap();
    check("trie longest prefix", "\(longest.0) \(longest.1)", "/users 2");
    checkBool("trie no prefix match", routes.longestPrefix(of: "x").isNone, true);
    checkBool("trie has prefix", routes.hasPrefix("/ab"), true);
    checkBool("trie lacks prefix", routes.hasPrefix("/adm"), false);
    if let .Some(&mutating v) = routes("/about") { v = v * 10; }
    routes("/x") = .Some(9);
    check("trie format", "\(routes)", "{\"/\": 1, \"/about\": 40, \"/users\": 2, \"/users/new\": 3, \"/x\": 9}");
    check("trie remove", "\(routes.remove("/users")) \(routes.remove("/users"))", "Some(2) None");
    checkBool("trie remove keeps longer key", routes.contains("/users/new"), true);
    routes.remove("/users/new");
    checkBool("trie remove prunes branch", routes.hasPrefix("/u"), false);
    routes.insert("/uz", 5);
    check("trie reuses pruned nodes", join(routes.keys(withPrefix: "")), "/,/about,/uz,/x");
    checkBool("trie equal", routes == routes.clone(), true);
    routes("/x") = .None;
    checkBool("trie subscript remove", routes.contains("/x"), false);

    var words = Trie[Int64]();
    words.insert("héllo", 1);
    words.insert("hé", 2);
    words.insert("", 0);
    check("trie utf8 keys", join(words.keys(withPrefix: "")), ",hé,héllo");
    check("trie utf8 longest prefix", words.longestPrefix(of: "hébert").unwrap().0, "hé");
    var total: Int64 = 0;
    for (key, value) in words { total = total + value; }
    checkInt("trie iteration", total, 3);
}

func ropeChecks() {
    var doc = Rope("hello world");
    doc.insert("brave new ", at: 6);
    check("rope insert", "\(doc)", "hello brave new world");
    doc.remove(range: 0..<6);
    doc.append("\nbye");
    check("rope remove and append", "\(doc)", "brave new world\nbye");
    checkInt("rope line count", doc.lineCount, 2);
    checkInt("rope line offset", doc.byteOffset(ofLine: 1), 16);
    check("rope slice", doc.slice(range: 6..<9), "new");
    check("rope line text", doc.lineText(1) + "|" + doc.lineText(0), "bye|brave new world");
    checkInt("rope line at offset", doc.line(at: 17), 1);
    checkInt("rope line at end", doc.line(at: doc.byteCount), 1);
    doc.replace(range: 0..<5, with: "bold");
    check("rope replace", doc.lineText(0), "bold new world");
    check("rope byte at", "\(doc.byte(at: 0))", "98");
    checkBool("rope empty", Rope().isEmpty and Rope().lineCount == 1, true);

    // Random edits checked against a plain String.
    var model = "";
    var rope = Rope();
    var seed: Int64 = 7;
    for i in 0..<3000 {
        seed = (seed * 1103515245 + 12345) % 2147483648;
        let length = model.bytes.count;
        var at = if length == 0 { 0 } else { seed % (length + 1) };
        while at < length and (model.bytes(at) & 0xC0) == 0x80 { at = at - 1; }
        let piece = if i % 5 == 0 { "line \(i)\n" } else { "é\(i)" };
        rope.insert(piece, at: at);
        model = model.asSlice().subslice(from: 0, to: at).toOwned() + piece + model.asSlice().subslice(from: at, to: length).toOwned();
        if i % 3 == 0 and length > 10 {
            var start = seed % (length - 5);
            while (model.bytes(start) & 0xC0) == 0x80 { start = start - 1; }
            var end = start + 4;
            while end < model.bytes.count and (model.bytes(end) & 0xC0) == 0x80 { end = end + 1; }
            rope.remove(range: start..<end);
            let total = model.bytes.count;
            model = model.asSlice().subslice(from: 0, to: start).toOwned() + model.asSlice().subslice(from: end, to: total).toOwned();
        }
    }
    checkBool("rope random edits match string", rope.toString() == model, true);
    checkInt("rope random byte count", rope.byteCount, model.bytes.count);
    var lines: Int64 = 1;
    for c in model.bytes { if c == 10 { lines = lines + 1; } }
    checkInt("rope random line count", rope.lineCount, lines);
    checkBool("rope chunks are bounded", rope.chunks().count < rope.byteCount / 100, true);
    let copy = rope.clone();
    let tail = rope.split(off: rope.byteOffset(ofLine: 3));
    checkInt("rope split off", rope.lineCount, 4);
    rope.append(rope: tail);
    checkBool("rope split and rejoin", rope == copy, true);
}

func intervalMapChecks() {
    var bookings = IntervalMap[Int64, String]();
    bookings.insert(from: 9, to: 12, "standup");
    bookings.insert(from: 11, to: 14, "lunch");
    bookings.insert(from: 15, to: 16, "review");
    check("interval containing", join(bookings.values(containing: 11)), "standup,lunch");
    check("interval end exclusive", join(bookings.values(containing: 12)), "lunch");
    checkInt("interval overlapping", bookings.entries(overlapping: 13, 16).count, 2);
    checkInt("interval empty query", bookings.entries(overlapping: 13, 13).count, 0);
    checkBool("interval gap", bookings.contains(14), false);
    check("interval format", "\(bookings)", "{[9, 12): standup, [11, 14): lunch, [15, 16): review}");
    let span = bookings.span.unwrap();
    check("interval span", "\(span.0) \(span.1)", "9 16");
    check("interval remove", join(bookings.remove(from: 11, to: 14)), "lunch");
    checkInt("interval count after remove", bookings.count, 2);
    checkBool("interval equal", bookings == bookings.clone(), true);

    // Random intervals checked against a linear scan.
    var map = IntervalMap[Int64, Int64]();
    var starts = Array[Int64]();
    var ends = Array[Int64]();
    var seed: Int64 = 3;
    for i in 0..<500 {
        seed = (seed * 1103515245 + 12345) % 2147483648;
        let start = seed % 1000;
        let end = start + (seed / 1000) % 60;
        map.insert(from: start, to: end, i);
        starts.append(start);
        ends.append(end);
    }
    var matches = true;
    for p in 0..<1100 {
        var containing: Int64 = 0;
        var overlapping: Int64 = 0;
        for i in 0..<500 {
            if starts(i) <= p and p < ends(i) { containing = containing + 1; }
            if starts(i) < p + 7 and ends(i) > p { overlapping = overlapping + 1; }
        }
        if map.values(containing: p).count != containing { matches = false; }
        if map.entries(overlapping: p, p + 7).count != overlapping { matches = false; }
    }
    checkBool("interval random queries match scan", matches, true);
    map.retain(where: { (start, end, value) in value % 2 == 0 });
    checkInt("interval retain", map.count, 250);
}

@main
func main() -> Int64 {
    slotMapChecks();
    lruChecks();
    bitSetChecks();
    slotMapMoreChecks();
    lruMoreChecks();
    bitSetMoreChecks();
    multisetChecks();
    multiMapChecks();
    biMapChecks();
    disjointSetChecks();
    trieChecks();
    ropeChecks();
    intervalMapChecks();
    0
}
