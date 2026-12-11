# containers

Collections beyond the std for Kestrel. The std has `Array`, `Dictionary`,
`Set`, `Deque`, `Heap`, and the ordered and sorted maps and sets. This package
holds the more specialized ones.

| Module | Type | Use it for |
| --- | --- | --- |
| `containers.slotmap` | `SlotMap[T]`, `SlotKey`, `SecondaryMap[T]` | Stable handles to values; trees and graphs without reference cycles |
| `containers.lru` | `LruCache[K, V, H]` | A bounded cache that evicts the least recently used entry |
| `containers.bitset` | `BitSet` | Dense sets of small non-negative integers, one bit each |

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

## Tests

```sh
lang/containers/tests/run.sh            # in-repo compiler, -O1
lang/containers/tests/run.sh path/to/kestrel 0
```
