# containers

Collections beyond the std for Kestrel. The std has `Array`, `Dictionary`,
`Set`, `Deque`, `Heap`, and the ordered and sorted maps and sets. This package
holds the more specialized ones.

| Module | Type | Use it for |
| --- | --- | --- |
| `containers.slotmap` | `SlotMap[T]`, `SlotKey`, `SecondaryMap[T]` | Stable handles to values; trees and graphs without reference cycles |
| `containers.lru` | `LruCache[K, V, H]` | A bounded cache that evicts the least recently used entry |
| `containers.bitset` | `BitSet` | Dense sets of small non-negative integers, one bit each |
| `containers.multiset` | `Multiset[T, H]` | Counting how many times each element appears (a bag or counter) |
| `containers.multimap` | `MultiMap[K, V, H]` | One key to many values |
| `containers.bimap` | `BiMap[L, R]` | One-to-one maps you look up from either side |
| `containers.disjoint_set` | `DisjointSet` | Union-find: merging groups and asking whether two elements are together |
| `containers.trie` | `Trie[V]` | String keys with prefix queries: autocomplete, routing, longest match |
| `containers.rope` | `Rope` | Large text with cheap edits anywhere, and line lookup |
| `containers.interval_map` | `IntervalMap[K, V]` | Values on ranges, queried by point or overlap |

## Installation

```toml
[dependencies]
containers = { path = "../../lang/containers" }
```

No dependencies beyond the std.

## Usage

### `SlotMap`

```kestrel
import containers.slotmap.(SlotMap, SlotKey)

var nodes = SlotMap[String]();
let root = nodes.insert("root");
nodes(root)              // Some("root")
nodes.remove(root);
nodes(root)              // null: the key is stale
let next = nodes.insert("next");   // reuses the slot with a new generation
nodes(root)              // still null
if let .Some(&mutating name) = nodes(next) { name = name + "!"; }   // in place
```

Insert, lookup and remove are O(1). A key carries its slot's generation, so it
stops working once its value is removed, even after the slot is reused.

- `insert(value) -> SlotKey`, `insert(with: (SlotKey) -> T)` for values that
  store their own key, `remove(key) -> T?`, `replace(key, with:) -> T?`
- `subscript(key)? -> T`: bind `&mutating` to edit in place; assigning `.Some`
  replaces a live value, `null` removes
- `contains(key)`, `count`, `isEmpty`, `keys`, `values`, `iter()` (slot order),
  `drain()`, `retain(where:)`, `clear()`, `reserveCapacity(additional:)`
- `==` when `T: Equatable`, formatting when `T: Formattable`

`SecondaryMap[T]` attaches extra data to another map's keys, indexed by slot
like the primary. A value stored under a key that has gone stale reads as
absent, so side tables never leak data onto a reused slot.

```kestrel
var ages = SecondaryMap[Int64]();
ages.insert(next, 36);
ages(next)               // Some(36)
```

### `LruCache`

```kestrel
import containers.lru.(LruCache)

var cache = LruCache[String, Int64](capacity: 2);
cache.insert("a", 1);
cache.insert("b", 2);
cache.lookup("a");          // Some(1): "a" is now most recent
cache.insert("c", 3);       // evicts and returns ("b", 2)
cache.keys                  // ["c", "a"], most recent first
cache.lookup("d", orInsert: { 4 })   // computes, stores and returns 4
if let .Some(&mutating v) = cache("a") { v = v + 10; }   // in place
```

Every operation is O(1) on average. `lookup`, `insert` and a `&mutating`
binding through the subscript count as a use; `peek`, `contains`, plain reads
through the subscript and iteration don't. `H` picks the key hasher, as in
`Dictionary`.

- `insert(key, value) -> (K, V)?` returns the evicted entry, if any
- `lookup(key)`, `lookup(key, orInsert:)`, `peek(key)`, `contains(key)`,
  `remove(key)`, `subscript(key)? -> V`
- `mostRecent`, `leastRecent`, `popLeastRecent()`, `resize(to:)`, `clear()`
- `capacity`, `count`, `isEmpty`, `keys`, `values`, `iter()` (most recent first)
- `==` (same entries in the same order) and formatting

### `BitSet`

```kestrel
import containers.bitset.(BitSet)

var seen: BitSet = [3, 64, 1];
seen.insert(10);            // true
seen.contains(64);          // true
"\(seen)"                   // "{1, 3, 10, 64}"
seen.union(BitSet(from: [2, 3]))   // {1, 2, 3, 10, 64}
seen.insert(range: 100..<200);      // two word writes
seen.complement(upTo: 8)            // {0, 2, 4, 5, 6, 7}
```

Membership and `count` are O(1); set algebra and range operations work 64
members at a time. Memory grows
with the largest member, so use `Set[Int64]` for a few large values.

- `insert`, `remove`, `toggle`, `contains`, `count`, `isEmpty`, `first`,
  `last`, `clear()`
- `insert(range:)`, `remove(range:)`, `toggle(range:)`, `complement(upTo:)`
- `union`, `intersection`, `difference`, `symmetricDifference` and their
  in-place `form…` versions; `isSubset(of:)`, `isDisjoint(with:)`
- `iter()`, `iter(from:)` and `toArray()` in ascending order
- `==` and `Hashable` ignore spare storage, so a `BitSet` can key a `Dictionary`

### `Multiset`

```kestrel
import containers.multiset.(Multiset)

var words: Multiset[String] = ["a", "b", "a", "c", "a"];
words.occurrences(of: "a")  // 3
words.count                 // 5, duplicates included
words.distinctCount         // 3
words.mostCommon(1)         // [("a", 3)]
```

- `insert(x)`, `insert(x, times:)`, `remove(x)`, `remove(x, times:)`,
  `removeAll(of:)`, `setCount(x, n)`, `contains`, `clear()`
- `sum`, `difference`, `union` (max of counts), `intersection` (min of
  counts), `formSum`, `formDifference`, `isSubset(of:)`
- `iter()` yields `(element, count)`; `toArray()`, `distinctElements`
- array literals, `==` and formatting; `H` picks the hasher

### `MultiMap`

```kestrel
import containers.multimap.(MultiMap)

var tags = MultiMap[String, String]();
tags.insert("fruit", "apple");
tags.insert("fruit", "pear");
tags("fruit")               // ["apple", "pear"]
tags("nut")                 // []
tags.remove("fruit", "apple");
```

- `insert(key, value)`, `insert(key, contentsOf:)`, `replaceValues(for:with:)`,
  `removeAll(for:)`, `retain(where:)`, `clear()`
- `remove(key, value)` and `contains(key, value)` when `V: Equatable`
- `count` (pairs), `keyCount`, `valueCount(for:)`, `keys`, `iter()` over pairs
- `==` and formatting; `H` picks the hasher

### `BiMap`

```kestrel
import containers.bimap.(BiMap)

var codes = BiMap[String, Int64]();
codes.insert("ok", 200);
codes.right(for: "ok")      // Some(200)
codes.left(for: 200)        // Some("ok")
codes.insert("fine", 200)   // [("ok", 200)]: the pair it displaced
codes.tryInsert("x", 200)   // false: 200 is taken
```

- `insert` removes and returns the pairs the new one collides with;
  `tryInsert` refuses instead
- `removeLeft`, `removeRight`, `containsLeft`, `containsRight`, `lefts`,
  `rights`, `inverted()`, `retain(where:)`, `clear()`, `==` and formatting

### `DisjointSet`

```kestrel
import containers.disjoint_set.(DisjointSet)

var groups = DisjointSet(count: 5);
groups.union(0, 1);
groups.union(3, 4);
groups.isConnected(0, 1)    // true
groups.groupCount           // 3
groups.allGroups()          // [[0, 1], [2], [3, 4]]
```

Elements are the indices `0..<count`, so pair it with an `Array` or a
`SlotMap`. `find`, `union` and `isConnected` are near O(1) (union by size
with path halving); they are `mutating` because lookups shorten paths.
Also `addElement()`, `groupSize(of:)` and `reset()`.

### `Trie`

```kestrel
import containers.trie.(Trie)

var routes = Trie[Int64]();
routes.insert("/users", 1);
routes.insert("/users/new", 2);
routes.keys(withPrefix: "/users")        // ["/users", "/users/new"]
routes.longestPrefix(of: "/users/42")    // Some(("/users", 1))
```

Operations cost the key's length, not the number of keys. Keys are compared as
UTF-8 bytes, so results come in byte (code point) order. It has a `ref`
subscript like the other maps, plus `entries(withPrefix:)`, `hasPrefix`,
`contains`, `remove` (which prunes unused branches), iteration, `==` and
formatting.

### `Rope`

```kestrel
import containers.rope.(Rope)

var doc = Rope("hello world");
doc.insert("brave new ", at: 6);
doc.remove(range: 0..<6);
doc.append("\nbye");
doc.lineCount               // 2
doc.lineText(1)             // "bye"
doc.byteOffset(ofLine: 1)   // 16
```

An AVL-balanced tree of chunks of up to 1 KiB. `insert`, `remove`, `replace`,
`slice`, `byte(at:)`, `line(at:)` and `byteOffset(ofLine:)` are O(log n) plus
the text moved. Offsets are UTF-8 byte offsets, and one inside a character is
an error. Also `append(rope:)`, `split(off:)`, `chunks()`, `toString()`, `==`
and formatting.

### `IntervalMap`

```kestrel
import containers.interval_map.(IntervalMap)

var bookings = IntervalMap[Int64, String]();
bookings.insert(from: 9, to: 12, "standup");
bookings.insert(from: 11, to: 14, "lunch");
bookings.values(containing: 11)          // ["standup", "lunch"]
bookings.entries(overlapping: 13, 16)    // [(11, 14, "lunch")]
```

Intervals are half-open and may overlap. Queries are O(log n + k); inserts and
removals are O(n), so it suits data that is read far more than it changes.
Also `remove(from:to:)`, `retain(where:)`, `contains`, `span`, iteration in
start order, `==` and formatting.

## Tests

```sh
lang/containers/tests/run.sh            # in-repo compiler, -O1
lang/containers/tests/run.sh path/to/kestrel 0
```
