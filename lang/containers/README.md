# containers

Collections beyond the std for Kestrel. The std has `Array`, `Dictionary`,
`Set`, `Deque`, `Heap`, and the ordered and sorted maps and sets. This package
holds the more specialized ones.

| Module | Type | Use it for |
| --- | --- | --- |
| `containers.slotmap` | `SlotMap[T]`, `SlotKey` | Stable handles to values; trees and graphs without reference cycles |
| `containers.lru` | `LruCache[K, V]` | A bounded cache that evicts the least recently used entry |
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
```

Insert, lookup and remove are O(1). A key carries its slot's generation, so it
stops working once its value is removed, even after the slot is reused.

- `insert(value) -> SlotKey`, `remove(key) -> T?`, `replace(key, with:) -> T?`
- `subscript(key) -> T?` (assigning `.Some` replaces a live value, `.None` removes)
- `contains(key)`, `count`, `isEmpty`, `keys`, `iter()` (slot order),
  `retain(where:)`, `clear()`

### `LruCache`

```kestrel
import containers.lru.(LruCache)

var cache = LruCache[String, Int64](capacity: 2);
cache.insert("a", 1);
cache.insert("b", 2);
cache.lookup("a");          // Some(1): "a" is now most recent
cache.insert("c", 3);       // evicts and returns ("b", 2)
cache.keys                  // ["c", "a"], most recent first
```

Every operation is O(1) on average. `lookup` and `insert` count as a use;
`peek` and `contains` don't.

- `insert(key, value) -> (K, V)?` returns the evicted entry, if any
- `lookup(key)`, `peek(key)`, `contains(key)`, `remove(key)`
- `mostRecent`, `leastRecent`, `popLeastRecent()`, `resize(to:)`, `clear()`
- `capacity`, `count`, `isEmpty`, `keys`

### `BitSet`

```kestrel
import containers.bitset.(BitSet)

var seen: BitSet = [3, 64, 1];
seen.insert(10);            // true
seen.contains(64);          // true
"\(seen)"                   // "{1, 3, 10, 64}"
seen.union(BitSet(from: [2, 3]))   // {1, 2, 3, 10, 64}
```

Membership is O(1) and set algebra works 64 members at a time. Memory grows
with the largest member, so use `Set[Int64]` for a few large values.

- `insert`, `remove`, `contains`, `count`, `isEmpty`, `first`, `last`, `clear()`
- `union`, `intersection`, `difference`, `symmetricDifference` and their
  in-place `form…` versions; `isSubset(of:)`, `isDisjoint(with:)`
- `iter()` and `toArray()` in ascending order; `==` ignores spare storage

## Tests

```sh
lang/containers/tests/run.sh            # in-repo compiler, -O1
lang/containers/tests/run.sh path/to/kestrel 0
```
