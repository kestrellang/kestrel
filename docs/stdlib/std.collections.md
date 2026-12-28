# std.collections

## struct `Array`

```kestrel
public struct Array[T, A = GlobalAllocator] where A: Allocator { /* private fields */ }
```

A dynamic, growable, contiguous-buffer array with copy-on-write storage.

`Array[T]` is the standard ordered-collection type. It supports
constant-time random access, amortized constant-time `append`, and
arbitrary-position insert/remove via shifting. Storage is shared between
copies until one of them mutates, at which point that copy lazily clones
the buffer (see "Memory Model" below). For non-owning views over an
existing buffer use `UnsafeSlice[T]`; for fixed-size or set-like collections
see `UnsafeSlice[T]`, `Set`, or `Dictionary`.

### Examples

```
let evens = [2, 4, 6, 8];
var names = Array[String]();
names.append("Alice");
names.append("Bob");

let copy = names;      // O(1) — shares storage with `names`
names.append("Carol"); // O(1) clone happens here, `copy` is unchanged

for n in names.iter() { ... }
let pivot = names.partition(by: { (n) in n.count > 3 });
```

### Indexing

The default subscript `arr(i)` panics on out-of-bounds. Variants exist
for every common policy, each an in-place place: `arr(checked: i)` is
`.None` when out of range, `unsafe arr(unchecked: i)` skips the bounds check
(UB on OOB), `arr(wrapped: i)` wraps with modulo (negative indices count
from the end), and `arr(clamped: i)` saturates into `[0, count-1]`.
Ranges take `arr(0..<3)`, `arr(checked: r)` and `arr(unchecked: r)`,
and `arr(within: r)` lends the part of `r` inside the array.

### Capacity & Reallocation

`count` is the number of elements; `capacity` is how many can fit
without reallocating. When `append` would exceed capacity the buffer
doubles (starting from 4 if previously zero). Use
`reserveCapacity(_:)` to pre-allocate, and
`shrinkToFit()` to release excess.

### Representation

Holds a single `CowBox[ArrayStorage[T, A]]` field. The storage is a
`(ptr, len, cap)` triple over a heap-allocated buffer.

### Memory Model

Reference-counted storage with copy-on-write *value* semantics. Copying
an `Array` is O(1) and shares the buffer; the next mutation on a shared
`Array` triggers `makeUnique()`, which deep-clones the buffer so the
mutation is invisible to other copies. The user-visible behavior is
indistinguishable from deep-copying on assignment.

### Guarantees

- Elements are stored contiguously and are accessible via `asPointer()`
  for FFI; the pointer is invalidated by any mutation that may
  reallocate.
- `count <= capacity` always.
- Iteration order is insertion order.
- Operations marked O(1) are amortized; growth is geometric.

_Defined in `lang/std/collections/array.ks`._

### Members

#### initializer `Empty`

```kestrel
public init() where A: Defaultable
```

Creates an empty array with no allocation.

Capacity starts at zero; the first `append` allocates a small
buffer (currently 4 elements). Use `init(capacity:)` if you can
pre-size to avoid the early growth steps.

##### Examples

```
var arr = Array[Int64]();
arr.count;     // 0
arr.capacity;  // 0
```

_Defined in `lang/std/collections/array.ks`._

#### initializer `From Generator`

```kestrel
public init(of: Int64, generatedBy: (Int64) -> T) where A: Defaultable
```

Creates an array of `count` elements computed by a per-index closure.

Allocates exactly `count` slots and invokes `gen(i)` once for each
`i` in `0..<count`. `count <= 0` produces an empty array. Use this
when each slot is a function of its index; for a constant value,
prefer `init(repeating:count:)`.

##### Examples

```
let squares = Array(of: 5, generatedBy: { (i) in i * i });  // [0, 1, 4, 9, 16]
let indices = Array(of: 3, generatedBy: { (i) in i });      // [0, 1, 2]
let empty   = Array(of: 0, generatedBy: { (i) in i });      // []
```

_Defined in `lang/std/collections/array.ks`._

#### initializer `From Iterable`

```kestrel
public init[I](from: I) where I: Iterable, I: not Static, I.Item == T, A: Defaultable
```

Creates an array by collecting every element produced by an iterable.

Drains `iterable` to completion via `append`, so the resulting
capacity is whatever the growth policy lands on (not necessarily
equal to `count`). For a sized source you can shave reallocations
by following with `shrinkToFit()`. See also `append(from:)`
to add elements to an existing array.

##### Examples

```
let fromRange = Array(from: 1..<5);         // [1, 2, 3, 4]
let fromSet   = Array(from: mySet);         // arbitrary order
let collected = lines.iter().collect();     // an iterator: use collect()
```

_Defined in `lang/std/collections/array.ks`._

#### initializer `From Storage`

```kestrel
init(storage: CowBox[ArrayStorage[T, A]])
```

Wraps an existing storage box in a new `Array`.

Module-internal — used by `clone()`, `ArrayBuilder.build()`, and
other `std.collections` code that constructs arrays from raw
storage.

_Defined in `lang/std/collections/array.ks`._

#### initializer `Repeating Value`

```kestrel
public init(repeating: T, count: Int64) where A: Defaultable
```

Creates an array of `count` identical copies of `value`.

Allocates exactly `count` slots and writes the same value into each.
`count <= 0` produces an empty array. Useful for initializing
fixed-size buffers; if you instead want each slot computed, use
`init(count:generator:)`.

##### Examples

```
let zeros = Array(repeating: 0, count: 5);    // [0, 0, 0, 0, 0]
let empty = Array(repeating: "x", count: 0);  // []
let pad   = Array(repeating: " ", count: 3);  // [" ", " ", " "]
```

_Defined in `lang/std/collections/array.ks`._

#### initializer `Repeating Value With Allocator`

```kestrel
public init(repeating: T, count: Int64, allocator: A)
```

`count` copies of `value`, allocated from `allocator`.

When `value` is copied byte for byte and its bytes are all zero, the
buffer comes from `allocator.allocateZeroed` and nothing is written:
zeroed memory already holds the copies.

##### Examples

```
var arena = ArenaAllocator();
let zeros = Array[Int64, ArenaAllocator](repeating: 0, count: 4, allocator: arena);
```

_Defined in `lang/std/collections/array.ks`._

#### typealias `Target`

```kestrel
type Target = Slice[T]
```

_Defined in `lang/std/collections/array.ks`._

#### initializer `With Allocator`

```kestrel
public init(allocator: A)
```

An empty array whose buffer will come from `allocator`. Nothing is
allocated until the first insert.

##### Examples

```
var arena = ArenaAllocator();
var xs = Array[Int64, ArenaAllocator](allocator: arena);
xs.append(1);  // allocated from the arena
```

_Defined in `lang/std/collections/array.ks`._

#### initializer `With Capacity`

```kestrel
public init(capacity: Int64) where A: Defaultable
```

Creates an empty array with at least the requested capacity reserved.

Equivalent to `Array()` followed by `reserveCapacity(...)`, but
done in a single allocation. A non-positive `capacity` behaves
like `init()` (no allocation). Panics if allocation fails.

##### Examples

```
var arr = Array[Int64](capacity: 1000);
arr.count;     // 0
arr.capacity;  // >= 1000 — no reallocation for first 1000 appends
```

_Defined in `lang/std/collections/array.ks`._

#### initializer `With Capacity And Allocator`

```kestrel
public init(capacity: Int64, allocator: A)
```

An empty array with room for `capacity` elements, allocated from
`allocator`. Panics on allocation failure.

_Defined in `lang/std/collections/array.ks`._

#### field `allocator`

```kestrel
public var allocator: A { get }
```

The allocator this array's buffer comes from.

_Defined in `lang/std/collections/array.ks`._

#### function `append`

```kestrel
public mutating func append(consuming T)
```

Appends `element` to the end of the array.

Amortized O(1). Triggers a reallocation (and COW if storage is
shared) when `count == capacity`. For appending many elements,
`reserveCapacity(...)` first to avoid intermediate growths; for
adding multiple elements at once see `append(contentsOf:)` or
`append(from:)`.

##### Examples

```
var arr = [1, 2];
arr.append(3);  // [1, 2, 3]
```

_Defined in `lang/std/collections/array.ks`._

#### function `append`

```kestrel
public mutating func append(contentsOf: &Slice[T])
```

Appends every element of `other` to the end of this array.

Reserves the exact required capacity in one growth step then
copies the elements over, so it's faster than calling `append`
in a loop. Sharing semantics: `other` is read-only here, but if
`self` shares storage with anything else, COW fires once at the
start. See also `append(from:)` for arbitrary iterable
sources.

##### Examples

```
var arr = [1, 2];
arr.append(contentsOf: [3, 4]);  // [1, 2, 3, 4]
arr.append(contentsOf: []);      // [1, 2, 3, 4]  — no-op
```

_Defined in `lang/std/collections/array.ks`._

#### function `append`

```kestrel
public mutating func append[I](from: I) where I: Iterable, I: not Static, I.Item == T
```

Appends every element produced by an arbitrary iterable.

Drains the iterable via `append`, so capacity grows geometrically
rather than to an exact target — for sized sources like another
`Array`, prefer `append(contentsOf:)`.

##### Examples

```
var arr = [1, 2];
arr.append(from: 3..<6);  // [1, 2, 3, 4, 5]
```

_Defined in `lang/std/collections/array.ks`._

#### function `asMutableSlice`

```kestrel
public mutating func asMutableSlice() -> &mutating Slice[T]
```

The elements as a writable slice, in place. Runs the copy-on-write
check first, so writes never reach a copy's buffer. The slice can
change elements, never the array's length.

_Defined in `lang/std/collections/array.ks`._

#### function `asSlice`

```kestrel
public func asSlice() -> &Slice[T]
```

The elements as a slice, in place. Valid until the array next
reallocates or is dropped.

_Defined in `lang/std/collections/array.ks`._

#### function `asUnsafeSlice`

```kestrel
public func asUnsafeSlice() -> UnsafeSlice[T]
```

The elements as a raw `(pointer, count)` view, for algorithms that
walk the buffer directly. Only valid until the array next changes,
so never hand it out.

_Defined in `lang/std/collections/array.ks`._

#### field `capacity`

```kestrel
public var capacity: Int64 { get }
```

The number of elements the buffer can hold without reallocating.

_Defined in `lang/std/collections/array.ks`._

#### function `chunks`

```kestrel
public func chunks(of: Int64) -> ChunksView[T]
```

See `Slice.chunks(of:)`.

_Defined in `lang/std/collections/views.ks`._

#### function `clear`

```kestrel
public mutating func clear()
```

Removes every element from the array, leaving capacity untouched.

O(1). The buffer is kept so subsequent appends don't reallocate
— if you want the memory back, follow with `shrinkToFit()`.

##### Examples

```
var arr = [1, 2, 3];
arr.clear();    // arr is []
arr.capacity;   // unchanged
```

_Defined in `lang/std/collections/array.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

The number of elements. O(1). Declared here rather than reached
through the `Slice` peel, so reading it lends no view.

_Defined in `lang/std/collections/array.ks`._

#### function `dedup`

```kestrel
public mutating func dedup() where T: Equatable
```

Removes runs of consecutive equal elements, in place.

Only adjacent duplicates collapse — non-adjacent equal values are
kept. To deduplicate globally, `sort()` first or, for `Hashable`
elements, use `unique()`. The non-mutating variant is `deduped()`.

##### Examples

```
var arr = [1, 1, 2, 2, 2, 3, 1, 1];
arr.dedup();  // [1, 2, 3, 1] — trailing 1s survive (not adjacent to first run)
```

_Defined in `lang/std/collections/array.ks`._

#### function `deduped`

```kestrel
public func deduped() -> Array[T, A] where T: Equatable
```

Returns a new array with consecutive duplicates removed; original
is unchanged.

Non-mutating mirror of `dedup()`. Same caveat: only adjacent
duplicates collapse.

##### Examples

```
[1, 1, 2, 2, 3].deduped();        // [1, 2, 3]
[1, 2, 1, 2].deduped();           // [1, 2, 1, 2] — none are adjacent
```

_Defined in `lang/std/collections/array.ks`._

#### function `drop`

```kestrel
public func drop(first: Int64) -> &Slice[T]
```

See `Slice.drop(first:)`.

_Defined in `lang/std/collections/slice.ks`._

#### function `drop`

```kestrel
public func drop(last: Int64) -> &Slice[T]
```

See `Slice.drop(last:)`.

_Defined in `lang/std/collections/slice.ks`._

#### function `ensureUnique`

```kestrel
public mutating func ensureUnique()
```

COW write barrier — deep-copies storage if shared.

_Defined in `lang/std/collections/array.ks`._

#### function `flatten`

```kestrel
public func flatten() -> Array[T.Item] where T: Iterable
```

Concatenates each element's iterator into a single
`Array[T.Item]`.

Drains every inner iterator in order. Empty inner sequences
disappear without affecting the surrounding ones. Element type
of the result is `T.Item`, the inner iterable's item type.

##### Examples

```
let nested = [[1, 2], [3, 4], [5]];
nested.flatten();  // [1, 2, 3, 4, 5]

let mixed = [[1], [], [2, 3]];
mixed.flatten();   // [1, 2, 3]
```

_Defined in `lang/std/collections/array.ks`._

#### function `insert`

```kestrel
public mutating func insert(T, at: Int64)
```

Inserts `element` at `index`, shifting later elements right by one.

O(n) in the number of elements after `index`. `index == count`
behaves like `append`. Triggers COW and may reallocate. For bulk
insertion at one location, prefer
`replaceSubrange(i..<i, with: ...)`.

##### Errors

Panics with `"Array.insert: index out of bounds"` if `index < 0`
or `index > count`.

##### Examples

```
var arr = [1, 3];
arr.insert(2, at: 1);  // [1, 2, 3]
arr.insert(0, at: 0);  // [0, 1, 2, 3]
arr.insert(4, at: 4);  // [0, 1, 2, 3, 4]  — append-equivalent
arr.insert(9, at: 99); // PANIC
```

_Defined in `lang/std/collections/array.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

`true` if the array has no elements. O(1).

_Defined in `lang/std/collections/array.ks`._

#### function `iterRange`

```kestrel
internal func iterRange(start: Int64, count: Int64) -> ArrayIterator[T, A]
```

Iterator over elements `[start, start + count)`, sharing the storage
(the slices' `iter()`). The caller has checked the range fits.

_Defined in `lang/std/collections/array.ks`._

#### function `mutatingRefs`

```kestrel
public mutating func mutatingRefs() -> ArrayMutatingRefsIterator[T, A]
```

Iterator over MUTABLE REFERENCES (`&mutating T`) to the elements,
for in-place updates without writeback. Each write runs the
copy-on-write check, so writes never leak into shared storage.

##### Examples

```
var xs = [1, 2, 3];
for x in xs.mutatingRefs() {
    x += 1;
}
// xs == [2, 3, 4]
```

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `partition`

```kestrel
public mutating func partition(by: some (T) -> Bool) -> Int64
```

Reorders elements in place so that all matching elements come
before all non-matching elements; returns the partition point.

The returned index is the count of matching elements (and the
index of the first non-matching one). This is an *unstable*
partition — relative order within each side is not preserved.
For a stable, allocating variant that returns two arrays, use
`partitioned(by:)`.

##### Examples

```
var arr = [1, 2, 3, 4, 5];
let pivot = arr.partition(by: { (x) in x % 2 == 0 });
// arr might be [2, 4, 3, 1, 5] (or another valid permutation)
// pivot == 2 — first two elements satisfy the predicate
```

_Defined in `lang/std/collections/array.ks`._

#### function `partitioned`

```kestrel
public func partitioned(by: some (T) -> Bool) -> (Array[T], Array[T]) where T: Copyable
```

Returns two new arrays: elements matching `predicate` first, then
elements that don't.

Stable: relative order within each side is preserved. Allocates
two new arrays — use `partition(by:)` for an in-place, unstable
reordering that avoids the allocation.

##### Examples

```
let (evens, odds) = [1, 2, 3, 4, 5].partitioned(by: { (x) in x % 2 == 0 });
// evens = [2, 4]
// odds  = [1, 3, 5]
```

_Defined in `lang/std/collections/array.ks`._

#### function `popFirst`

```kestrel
public mutating func popFirst() -> T?
```

Removes and returns the first element, or `None` if the array is
empty.

O(n) — every following element shifts left by one. If you can
tolerate it, `popLast()` from the back is O(1). For inspection
without removal, use `first`.

##### Examples

```
var arr = [1, 2, 3];
arr.popFirst();  // Some(1), arr is [2, 3]
arr.popFirst();  // Some(2), arr is [3]
```

_Defined in `lang/std/collections/array.ks`._

#### function `popLast`

```kestrel
public mutating func popLast() -> T?
```

Removes and returns the last element, or `None` if the array is empty.

O(1). Capacity is retained for reuse — only `len` is decremented.
The mirror operation `popFirst()` is O(n) because it must shift
the remainder. To inspect the last element without removing, use
`last`.

##### Examples

```
var arr = [1, 2, 3];
arr.popLast();  // Some(3), arr is [1, 2]
arr.popLast();  // Some(2), arr is [1]
arr.popLast();  // Some(1), arr is []
arr.popLast();  // None,    arr is still []
```

_Defined in `lang/std/collections/array.ks`._

#### function `prefix`

```kestrel
public func prefix(Int64) -> &Slice[T]
```

See `Slice.prefix(count:)`.

_Defined in `lang/std/collections/slice.ks`._

#### function `prepend`

```kestrel
public mutating func prepend(T)
```

Inserts `element` at the front. O(n): every element shifts right by
one. The mirror of `append`, as `popFirst()` mirrors `popLast()`;
use a `Deque` when both ends are hot.

##### Examples

```
var arr = [2, 3];
arr.prepend(1);  // [1, 2, 3]
```

_Defined in `lang/std/collections/array.ks`._

#### function `refs`

```kestrel
public func refs() -> ArrayRefsIterator[T, A]
```

Iterator over SHARED REFERENCES (`&T`) to the elements, in place —
no copies, no clones. It borrows the array, so it can't outlive it.

##### Examples

```
let words = ["alpha", "beta"];
for w in words.refs() {
    print(w.len());   // reads in place — no element copy
}
```

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `remove`

```kestrel
public mutating func remove(at: Int64) -> T
```

Removes and returns the element at `index`, shifting later
elements left.

O(n - index). Capacity is retained. For removing many elements at
once, prefer `removeSubrange(range:)`. To remove the *first*
element by *value* see the `Equatable` extension's
`remove(element:)`.

##### Errors

Panics with `"Array.remove: index out of bounds"` if `index < 0`
or `index >= count`.

##### Examples

```
var arr = [1, 2, 3, 4];
arr.remove(at: 1);  // returns 2; arr is [1, 3, 4]
arr.remove(at: 9);  // PANIC
```

_Defined in `lang/std/collections/array.ks`._

#### function `remove`

```kestrel
public mutating func remove(T) -> Bool where T: Equatable
```

Removes the first element equal to `element`. Returns whether a
removal occurred.

Performs `firstIndex(of:)` then `remove(at:)`. To strip every
occurrence in one pass, use `removeAll(element:)`.

##### Examples

```
var arr = [1, 2, 3, 2];
arr.remove(2);  // true; arr is [1, 3, 2]
arr.remove(5);  // false; arr unchanged
```

_Defined in `lang/std/collections/array.ks`._

#### function `removeAll`

```kestrel
public mutating func removeAll(where: consuming some (T) -> Bool)
```

Removes every element for which `predicate` returns true.

The inverse of `retain(where:)` — implemented as
`retain` over the negated predicate. O(n), stable.

##### Examples

```
var arr = [1, 2, 3, 4, 5];
arr.removeAll(where: { (x) in x % 2 == 0 });  // [1, 3, 5]

var names = ["Alice", "", "Bob", ""];
names.removeAll(where: { (s) in s.isEmpty });  // ["Alice", "Bob"]
```

_Defined in `lang/std/collections/array.ks`._

#### function `removeAll`

```kestrel
public mutating func removeAll(T) where T: Equatable
```

Removes every element equal to `element`.

Implemented as `retain` with a negated equality predicate —
O(n), single pass, stable. To remove only the first occurrence
use `remove(element:)`.

##### Examples

```
var arr = [1, 2, 3, 2, 4, 2];
arr.removeAll(2);  // [1, 3, 4]
```

_Defined in `lang/std/collections/array.ks`._

#### function `removeSubrange`

```kestrel
public mutating func removeSubrange[R](R) where R: SeqRange
```

Removes every element in `range`, shifting later elements left.

O(count - range.end + range.length). Empty ranges are no-ops.
Capacity is retained — call `shrinkToFit()` to release it. For
"remove these and put others back" use `replaceSubrange(...)`.

##### Errors

Panics with `"Array.removeSubrange: range out of bounds"` if
`range.start < 0`, `range.end > count`, or
`range.start > range.end`.

##### Examples

```
var arr = [1, 2, 3, 4, 5];
arr.removeSubrange(1..<4);  // arr is [1, 5]
arr.removeSubrange(0..<0);  // no-op
```

_Defined in `lang/std/collections/array.ks`._

#### function `replaceSubrange`

```kestrel
public mutating func replaceSubrange[R, B](R, with: Array[T, B]) where R: SeqRange, B: Allocator
```

Replaces the elements in `range` with the elements of `replacement`.

`replacement.count` need not equal the range length — the array
shrinks or grows accordingly, shifting the trailing elements once.
Use `range == i..<i` to insert without removing, or
`replacement == []` to remove without inserting (equivalent to
`removeSubrange(...)`). May reallocate; triggers COW.

##### Errors

Panics with `"Array.replaceSubrange: range out of bounds"` if
`range.start < 0`, `range.end > count`, or
`range.start > range.end`.

##### Examples

```
var arr = [1, 2, 3, 4, 5];
arr.replaceSubrange(1..<4, with: [20, 30]);    // [1, 20, 30, 5]
arr.replaceSubrange(1..<1, with: [9, 9]);      // insert: [1, 9, 9, 20, 30, 5]
arr.replaceSubrange(0..<2, with: Array[Int64]());  // remove: [9, 20, 30, 5]
```

_Defined in `lang/std/collections/array.ks`._

#### function `reserveCapacity`

```kestrel
public mutating func reserveCapacity(Int64)
```

Reserves enough capacity to hold at least `minimumCapacity` elements.

A no-op when capacity already suffices. The actual capacity after
the call may exceed the request because growth rounds up via the
doubling policy. Pair with bulk inserts to skip intermediate
reallocations. The opposite operation is `shrinkToFit()`.

##### Examples

```
var arr = Array[Int64]();
arr.reserveCapacity(1000);
for i in 0..<1000 {
        arr.append(i);  // no reallocations
}
```

_Defined in `lang/std/collections/array.ks`._

#### function `retain`

```kestrel
public mutating func retain(where: some (T) -> Bool)
```

Keeps only elements for which `predicate` returns true; removes
the rest in place.

O(n), single pass, stable (relative order preserved). The mirror
operation is `removeAll(where:)`. For a copy instead of an
in-place edit, use `iter().filter(...).collect()`.

##### Examples

```
var arr = [1, 2, 3, 4, 5];
arr.retain(where: { (x) in x % 2 == 0 });  // [2, 4]
```

_Defined in `lang/std/collections/array.ks`._

#### function `reverse`

```kestrel
public mutating func reverse()
```

Reverses the order of elements in place.

O(n). Triggers COW. For a non-mutating variant returning a new
array, use `reversed()`.

##### Examples

```
var arr = [1, 2, 3];
arr.reverse();  // [3, 2, 1]
```

_Defined in `lang/std/collections/array.ks`._

#### field `reversed`

```kestrel
public var reversed: ReversedView[T] { get }
```

See `Slice.reversed`.

_Defined in `lang/std/collections/views.ks`._

#### function `rotate`

```kestrel
public mutating func rotate(by: Int64)
```

Rotates the elements in place by `amount` positions to the left.

Implemented with the three-reversal algorithm — O(n) time,
O(1) extra space. Negative `amount` rotates right; the actual
rotation is `amount mod count`, so very large amounts wrap. A
no-op when `count <= 1` or the normalized amount is zero.

##### Examples

```
var arr = [1, 2, 3, 4, 5];
arr.rotate(by:  2);  // [3, 4, 5, 1, 2]
arr.rotate(by: -1);  // [2, 3, 4, 5, 1]
arr.rotate(by:  7);  // same as rotate(by: 2) for count == 5
```

_Defined in `lang/std/collections/array.ks`._

#### function `setCount`

```kestrel
public mutating func setCount(Int64)
```

Sets `count` without touching any element: claims slots filled
through `spareCapacity`, or forgets trailing ones without dropping
them. Panics when `newCount` is negative or above `capacity`.

##### Safety

Every slot below `newCount` must hold an initialized element.

_Defined in `lang/std/collections/array.ks`._

#### function `shrinkToFit`

```kestrel
public mutating func shrinkToFit()
```

Releases unused capacity by reallocating to fit `count` exactly.

Useful after a bulk removal or when you've finished building a
large array. A no-op when `capacity == count`. For an empty
array, fully deallocates the buffer (capacity drops to 0).
Triggers COW.

##### Examples

```
var arr = Array[Int64](capacity: 1000);
arr.append(1);
arr.shrinkToFit();   // capacity reduced to 1
arr.clear();
arr.shrinkToFit();   // capacity reduced to 0, buffer freed
```

_Defined in `lang/std/collections/array.ks`._

#### function `shuffle`

```kestrel
public mutating func shuffle(using: mutating some RandomNumberGenerator)
```

Shuffles the array in place using `rng`.

Uses the Fisher-Yates algorithm — every permutation is equally
likely, given a uniform RNG. Passing the same seeded `rng`
produces a deterministic shuffle, which is the usual reason to
reach for this overload over the no-arg `shuffle()`.

##### Examples

```
var arr = [1, 2, 3, 4, 5];
var rng = Lcg64(seed: 42);
arr.shuffle(using: rng);  // deterministic for the seed
```

_Defined in `lang/std/collections/array.ks`._

#### function `shuffle`

```kestrel
public mutating func shuffle()
```

Shuffles the array in place using a fresh default RNG.

Convenience over `shuffle(using:)`. The result is non-deterministic
across calls — pass an explicit `Lcg64(seed: ...)` (or other
`RandomNumberGenerator`) when you need reproducibility.

##### Examples

```
var arr = [1, 2, 3, 4, 5];
arr.shuffle();  // e.g. [3, 1, 5, 2, 4]
```

_Defined in `lang/std/collections/array.ks`._

#### function `shuffled`

```kestrel
public func shuffled(using: mutating some RandomNumberGenerator) -> Array[T, A]
```

Returns a new array shuffled with `rng`. The original is unchanged.

The non-mutating mirror of `shuffle(using:)`. Internally clones via
COW (cheap until the next mutation) and shuffles the copy.

##### Examples

```
let arr = [1, 2, 3, 4, 5];
var rng = Lcg64(seed: 42);
let result = arr.shuffled(using: rng);
// arr is still [1, 2, 3, 4, 5]
```

_Defined in `lang/std/collections/array.ks`._

#### function `shuffled`

```kestrel
public func shuffled() -> Array[T, A]
```

Returns a new array shuffled with a default RNG. Original unchanged.

Convenience over `shuffled(using:)`. Non-deterministic between
calls.

##### Examples

```
let arr = [1, 2, 3, 4, 5];
let shuffled = arr.shuffled();  // e.g. [4, 2, 5, 1, 3]
// arr is still [1, 2, 3, 4, 5]
```

_Defined in `lang/std/collections/array.ks`._

#### function `sort`

```kestrel
public mutating func sort() where T: Comparable
```

Sorts the array in ascending order using the natural `<` ordering.

Uses introsort — O(n log n) worst-case. For descending or custom
orderings pass a comparator to `sort(by:)`. Non-mutating variant:
`sorted()`.

##### Examples

```
var arr = [3, 1, 4, 1, 5];
arr.sort();  // [1, 1, 3, 4, 5]
```

_Defined in `lang/std/collections/array.ks`._

#### function `sort`

```kestrel
public mutating func sort(by: some (T, T) -> Bool)
```

Sorts the array in place using a `<`-style comparator.

The comparator returns `true` when its first argument should come
before the second. Uses introsort — quicksort with heapsort
fallback when recursion exceeds 2·log₂(n), and insertion sort for
partitions ≤ 16 elements. O(n log n) worst-case. Pass a reversed
comparator for descending order.

##### Examples

```
var arr = [1, 5, 3, 2, 4];
arr.sort(by: { (a, b) in a > b });  // [5, 4, 3, 2, 1] descending
```

_Defined in `lang/std/collections/array.ks`._

#### function `sort`

```kestrel
public mutating func sort[K](byKey: consuming (T) -> K) where K: Comparable
```

Sorts the array in place by an extracted `Comparable` key.

##### Examples

```
var people = [Person("Alice", 30), Person("Bob", 25)];
people.sort(byKey: { (p) in p.age });
```

_Defined in `lang/std/collections/array.ks`._

#### function `sorted`

```kestrel
public func sorted(by: some (T, T) -> Bool) -> Array[T, A]
```

Returns a new array sorted by a custom comparator. Original unchanged.

##### Examples

```
let arr = [3, 1, 2];
let desc = arr.sorted(by: { (a, b) in a > b });  // [3, 2, 1]
```

_Defined in `lang/std/collections/array.ks`._

#### function `sorted`

```kestrel
public func sorted[K](byKey: consuming (T) -> K) -> Array[T, A] where K: Comparable
```

Returns a new array sorted by an extracted `Comparable` key;
original unchanged.

##### Examples

```
let words = ["hi", "hello", "hey"];
let byLen = words.sorted(byKey: { (w) in w.count });
```

_Defined in `lang/std/collections/array.ks`._

#### function `spareCapacity`

```kestrel
public mutating func spareCapacity() -> &mutating Slice[T]
```

The `capacity - count` slots past the last element, for filling in
place (a stream `read` straight into the array, say); `setCount`
then claims the filled ones. Grow first with `reserveCapacity`.

##### Safety

The slots are uninitialized: nothing may be read from one before
it is written, and only slots that were written may be claimed.

##### Examples

```
var bytes = Array[UInt8]();
bytes.reserveCapacity(4096);
let n = try input.read(into: unsafe bytes.spareCapacity());
unsafe bytes.setCount(bytes.count + n);
```

_Defined in `lang/std/collections/array.ks`._

#### function `split`

```kestrel
public func split(where: consuming (T) -> Bool) -> ArraySplitWhereView[T]
```

See `Slice.split(where:)`.

_Defined in `lang/std/collections/views.ks`._

#### function `split`

```kestrel
public func split(by: T) -> ArraySplitView[T] where T: Equatable
```

See `Slice.split(by:)`.

_Defined in `lang/std/collections/views.ks`._

#### subscript `subscript`

```kestrel
public subscript[I](I) -> I.SliceOutput where I: SliceIndex[T] { ref mutating ref }
```

Element access and sub-slicing, in place: `xs(2)` is a reference to
an element (`let x = xs(2)` binds a copy), `xs(1..<3)` a `Slice` of
the array's elements. Writes (`xs(0) = v`, `xs(0) += 1`,
`xs(0..<2).sort()`) run the copy-on-write check first. Panics when
the index or range doesn't fit.

Copying the array inside the same expression that uses the place
(`f(xs(0), xs)` with a mutating first argument) re-shares the buffer,
so the write can show through the copy: accepted stage-1 behavior,
recorded in the references semantics.

_Defined in `lang/std/collections/array.ks`._

#### subscript `subscript`

```kestrel
public subscript[I](unchecked: I) -> I.SliceOutput where I: SliceIndex[T] { ref mutating ref }
```

Like `xs(index)`, without the bounds check.

##### Safety

`index` must be in range. Out of range is undefined behavior.

_Defined in `lang/std/collections/array.ks`._

#### subscript `subscript`

```kestrel
public subscript[I](checked: I) -> I.SliceOutput? where I: SliceIndex[T] { ref mutating ref }
```

Like `xs(index)`, but the place may not exist: `.None` instead of a
panic when out of range. Reading copies the element out (`T?`) or
lends the slice; `if let .Some(&mutating v) = xs(checked: i)` writes
in place.

_Defined in `lang/std/collections/array.ks`._

#### subscript `subscript`

```kestrel
public subscript(clamped: Int64) -> T? { ref mutating ref }
```

The element at `index` saturated into `0..<count`, in place, or
`.None` for an empty array.

_Defined in `lang/std/collections/array.ks`._

#### subscript `subscript`

```kestrel
public subscript[R](within: R) -> Slice[T] where R: SeqRange { ref mutating ref }
```

The part of `range` that lies within the array, in place (always
valid, possibly empty).

_Defined in `lang/std/collections/array.ks`._

#### subscript `subscript`

```kestrel
public subscript(wrapped: Int64) -> T? { ref mutating ref }
```

The element at `index` modulo `count` (negative indices count from
the end), in place, or `.None` for an empty array.

_Defined in `lang/std/collections/array.ks`._

#### function `suffix`

```kestrel
public func suffix(Int64) -> &Slice[T]
```

See `Slice.suffix(count:)`.

_Defined in `lang/std/collections/slice.ks`._

#### function `swap`

```kestrel
public mutating func swap(at: Int64, with: Int64)
```

Swaps the elements at indices `i` and `j` in place.

O(1). A no-op when `i == j`. Triggers COW.

##### Errors

Panics with `"Array.swap: index out of bounds"` if either index
is `< 0` or `>= count`.

##### Examples

```
var arr = [1, 2, 3];
arr.swap(at: 0, with: 2);  // [3, 2, 1]
arr.swap(at: 1, with: 1);  // [3, 2, 1] — no-op
arr.swap(at: 0, with: 9);  // PANIC
```

_Defined in `lang/std/collections/array.ks`._

#### function `windows`

```kestrel
public func windows(of: Int64) -> WindowsView[T]
```

See `Slice.windows(of:)`.

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = T
```

`Iterable` element type — the element produced by `iter().next()`.

_Defined in `lang/std/collections/array.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = ArrayIterator[T, A]
```

`Iterable` iterator type — the concrete iterator returned by `iter()`.

_Defined in `lang/std/collections/array.ks`._

#### function `iter`

```kestrel
public func iter() -> ArrayIterator[T, A]
```

Returns a forward iterator over the array's elements, as they are now:
the iterator shares the storage, so later mutation of the array copies
first and the iteration is unaffected.

_Defined in `lang/std/collections/array.ks`._

### Implements `Cloneable`

#### function `clone`

```kestrel
public func clone() -> Array[T, A]
```

Returns an `Array[T]` sharing the same storage; the deep copy is
deferred until either side mutates.

O(1) — just bumps the storage `CowBox`'s refcount. The first
mutation on either the original or the clone triggers
`makeUnique()`, which deep-copies the buffer so the two arrays
diverge.

##### Examples

```
let a = [1, 2, 3];
var b = a.clone();  // O(1), shares storage
b.append(4);        // b deep-copies here; a is unchanged
```

_Defined in `lang/std/collections/array.ks`._

### Implements `ExpressibleByArrayLiteral`

_Conditional: `where A: Defaultable`._

### Implements `_ExpressibleByArrayLiteral`

_Conditional: `where A: Defaultable`._

#### typealias `Element`

```kestrel
type Element = T where A: Defaultable
```

Array-literal element type.

_Defined in `lang/std/collections/array.ks`._

#### typealias `Element`

```kestrel
type Element = T
```

`ArrayMatchable` element type — what the pattern bindings extract.

_Defined in `lang/std/collections/array.ks`._

### Implements `Defaultable`

_Conditional: `where A: Defaultable`._

### Implements `Equatable`

_Conditional: `where T: Equatable`._

#### function `isEqual`

```kestrel
public func isEqual(to: Array[T, A]) -> Bool where T: Equatable
```

Element-wise equality: same count, equal elements in order.

_Defined in `lang/std/collections/array.ks`._

### Implements `ArrayMatchable`

#### typealias `Rest`

```kestrel
type Rest = &Slice[T]
```

`..rest` binds a slice of the array's elements.

_Defined in `lang/std/collections/array.ks`._

### Implements `Hashable`

_Conditional: `where T: Hashable`._

#### function `hash`

```kestrel
public func hash[H](into: mutating H) where H: Hasher, T: Hashable
```

Order-sensitive hash: feeds the element count, then each element
front to back, into `hasher`.

The count prefix disambiguates nested-collection layouts (e.g.
`[[1], [2]]` vs `[[1, 2], []]`). Consistent with the `Equatable`
conformance: equal arrays produce equal hashes.

##### Examples

```
var h = DefaultHasher();
[1, 2, 3].hash(into: h);
let digest = h.finish();
```

_Defined in `lang/std/collections/array.ks`._

### Implements `Formattable`

_Conditional: `where T: Formattable`._

#### function `format`

```kestrel
public func format(into: mutating some Formatter, FormatOptions) where T: Formattable
```

Writes `[e1, e2, ...]`, each element formatted with `options`.

_Defined in `lang/std/collections/array.ks`._

### Implements `MutableIndirection`

#### field `value`

```kestrel
public var value: Slice[T] { ref mutating ref }
```

_Defined in `lang/std/collections/array.ks`._

### Implements `DecaysFrom`

_Conditional: `where T: Copyable`._

## struct `ArrayBuilder`

```kestrel
public struct ArrayBuilder[T, A = GlobalAllocator] where A: Allocator { /* private fields */ }
```

Write-only buffer for efficient array construction. No COW, no
`RcBox`, no `isUnique` checks — every append writes directly through
the pointer.

`build()` transfers ownership of the buffer into a new `Array[T]`
without copying. The builder resets to empty and can be reused.

### Examples

```
var b = ArrayBuilder[Int64](capacity: 3);
b.append(1);
b.append(2);
b.append(3);
let arr = b.build();   // [1, 2, 3], zero-copy
```

### Representation

`(ptr: Pointer[T], len: Int64, cap: Int64)`.

### Memory Model

Owns its buffer directly — no reference counting during
construction. `build()` donates the buffer to an `Array[T]` and
leaves the builder empty. `deinit` frees the buffer if `build()`
was never called.

_Defined in `lang/std/collections/builder.ks`._

### Members

#### initializer `Empty`

```kestrel
public init() where A: Defaultable
```

Creates an empty builder with no allocation.

_Defined in `lang/std/collections/builder.ks`._

#### initializer `With Allocator`

```kestrel
public init(allocator: A)
```

An empty builder whose buffer (and the built array's) comes from
`allocator`. Nothing is allocated until the first append.

_Defined in `lang/std/collections/builder.ks`._

#### initializer `With Capacity`

```kestrel
public init(capacity: Int64) where A: Defaultable
```

Creates an empty builder with at least `capacity` elements
preallocated.

_Defined in `lang/std/collections/builder.ks`._

#### initializer `With Capacity And Allocator`

```kestrel
public init(capacity: Int64, allocator: A)
```

An empty builder with room for `capacity` elements, allocated from
`allocator`. Panics on allocation failure.

_Defined in `lang/std/collections/builder.ks`._

#### function `append`

```kestrel
public mutating func append(T)
```

Appends a single element.

_Defined in `lang/std/collections/builder.ks`._

#### function `append`

```kestrel
public mutating func append(contentsOf: &Slice[T])
```

Appends every element of `other` (an `Array`, a `Slice`, or anything
else that lends a `Slice`), copying in a single pass.

_Defined in `lang/std/collections/builder.ks`._

#### function `append`

```kestrel
public mutating func append[I](from: I) where I: Iterable, I: not Static, I.Item == T
```

Appends every element produced by `iterable`.

_Defined in `lang/std/collections/builder.ks`._

#### function `build`

```kestrel
public mutating func build() -> Array[T, A]
```

Transfers the buffer into a new `Array[T]` without copying. The
builder resets to empty and can be reused.

_Defined in `lang/std/collections/builder.ks`._

#### field `capacity`

```kestrel
public var capacity: Int64 { get }
```

Allocated capacity in elements.

_Defined in `lang/std/collections/builder.ks`._

#### function `clear`

```kestrel
public mutating func clear()
```

Resets length to zero, keeping the allocated buffer for reuse.

_Defined in `lang/std/collections/builder.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

Number of elements written so far.

_Defined in `lang/std/collections/builder.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

True when nothing has been written.

_Defined in `lang/std/collections/builder.ks`._

## struct `ArrayIterator`

```kestrel
public struct ArrayIterator[T, A = GlobalAllocator] where A: Allocator { /* private fields */ }
```

Forward iterator over an `Array[T]`: an `UnsafeSliceIterator[T]` cursor plus
a share of the array's storage.

The share keeps the buffer alive and marks it shared, so the iterator sees
the array's value at the moment `iter()` was called (value semantics, as in
Swift): appending to or reassigning the array while iterating copies or
drops the array's own buffer, never the one being read, and an iterator
returned from a function outlives the array it came from.

### Representation

A `CowBox` share (one refcount) and the `(ptr, remaining)` cursor.

_Defined in `lang/std/collections/array.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = T
```

_Defined in `lang/std/collections/array.ks`._

#### function `next`

```kestrel
public mutating func next() -> Optional[T]
```

Yields the next element, or `.None` at the end.

_Defined in `lang/std/collections/array.ks`._

### Implements `DoubleEndedIterator`

#### function `nextBack`

```kestrel
public mutating func nextBack() -> Optional[T]
```

Yields the last remaining element, or `.None` at the end.

_Defined in `lang/std/collections/array.ks`._

### Implements `Cloneable`

#### function `clone`

```kestrel
public func clone() -> ArrayIterator[T, A]
```

An independent cursor at the same position, holding its own share.

_Defined in `lang/std/collections/array.ks`._

## struct `ArrayMutatingRefsIterator`

```kestrel
public struct ArrayMutatingRefsIterator[T, A = GlobalAllocator] where A: Allocator { /* private fields */ }
```

Iterator over `&mutating T` references to an array's elements, for
in-place updates (`for x in xs.mutatingRefs() { x += 1 }`). Returned by
`Array.mutatingRefs()`. Each write goes through the array's own
element accessor, so it runs the copy-on-write check: a copy of the
array taken during the loop keeps its old contents.

_Defined in `lang/std/collections/slice_algorithms.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = &mutating T
```

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `next`

```kestrel
public mutating func next() -> Optional[&mutating T]
```

_Defined in `lang/std/collections/slice_algorithms.ks`._

## struct `ArrayRefsIterator`

```kestrel
public struct ArrayRefsIterator[T, A = GlobalAllocator] where A: Allocator { /* private fields */ }
```

Iterator over `&T` references to a range of an array's elements.
Returned by `Array.refs()`. It borrows the
array and reads each element through it, so a reference can't
outlive the array. Stops early if the array gets shorter.

_Defined in `lang/std/collections/slice_algorithms.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = &T
```

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `next`

```kestrel
public mutating func next() -> Optional[&T]
```

_Defined in `lang/std/collections/slice_algorithms.ks`._

## struct `ArraySplitIterator`

```kestrel
public struct ArraySplitIterator[T] where T: Equatable { /* private fields */ }
```

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = &Slice[T]
```

_Defined in `lang/std/collections/views.ks`._

#### function `next`

```kestrel
public mutating func next() -> Optional[&Slice[T]]
```

_Defined in `lang/std/collections/views.ks`._

## struct `ArraySplitView`

```kestrel
public struct ArraySplitView[T] where T: Equatable { /* private fields */ }
```

Multi-pass lazy view over the segments produced by splitting on each
occurrence of a separator value. (Named `ArraySplitView` to avoid
collision with `std.text.SplitView`.)

_Defined in `lang/std/collections/views.ks`._

### Members

#### field `count`

```kestrel
public var count: Int64 { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

_Defined in `lang/std/collections/views.ks`._

#### function `toOwned`

```kestrel
public func toOwned() -> Array[Array[T]]
```

Copies every segment into an owned array.

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = &Slice[T]
```

_Defined in `lang/std/collections/views.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = ArraySplitIterator[T]
```

_Defined in `lang/std/collections/views.ks`._

#### function `iter`

```kestrel
public func iter() -> ArraySplitIterator[T]
```

_Defined in `lang/std/collections/views.ks`._

## struct `ArraySplitWhereIterator`

```kestrel
public struct ArraySplitWhereIterator[T] { /* private fields */ }
```

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = &Slice[T]
```

_Defined in `lang/std/collections/views.ks`._

#### function `next`

```kestrel
public mutating func next() -> Optional[&Slice[T]]
```

_Defined in `lang/std/collections/views.ks`._

## struct `ArraySplitWhereView`

```kestrel
public struct ArraySplitWhereView[T] { /* private fields */ }
```

Multi-pass lazy view over the segments produced by splitting on each
element matching a predicate. No `Equatable` requirement.
(Named `ArraySplitWhereView` to avoid collision with
`std.text.SplitWhereView`.)

_Defined in `lang/std/collections/views.ks`._

### Members

#### field `count`

```kestrel
public var count: Int64 { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

_Defined in `lang/std/collections/views.ks`._

#### function `toOwned`

```kestrel
public func toOwned() -> Array[Array[T]]
```

Copies every segment into an owned array.

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = &Slice[T]
```

_Defined in `lang/std/collections/views.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = ArraySplitWhereIterator[T]
```

_Defined in `lang/std/collections/views.ks`._

#### function `iter`

```kestrel
public func iter() -> ArraySplitWhereIterator[T]
```

_Defined in `lang/std/collections/views.ks`._

## typealias `ArrayTypeOperator`

```kestrel
public type ArrayTypeOperator[T] = Array[T, GlobalAllocator]
```

Compiler-recognized type alias that lets `[T]` desugar to `Array[T]`.

Allows annotations like `let xs: [Int64] = [1, 2, 3]` instead of
requiring the user to spell out `Array[Int64]`. Not intended for
direct use — the parser inserts it automatically when it sees the
`[T]` shorthand in a type position.

### Examples

```
let xs: [Int64] = [1, 2, 3];   // same as: Array[Int64]
func sum(of values: [Float]) -> Float { ... }
```

_Defined in `lang/std/collections/array.ks`._

## struct `ChunksIterator`

```kestrel
public struct ChunksIterator[T] { /* private fields */ }
```

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = &Slice[T]
```

_Defined in `lang/std/collections/views.ks`._

#### function `next`

```kestrel
public mutating func next() -> Optional[&Slice[T]]
```

_Defined in `lang/std/collections/views.ks`._

## struct `ChunksView`

```kestrel
public struct ChunksView[T] { /* private fields */ }
```

Multi-pass lazy view over non-overlapping `chunkSize`-sized segments.
The last chunk is shorter when the count isn't a multiple of the size.

_Defined in `lang/std/collections/views.ks`._

### Members

#### field `count`

```kestrel
public var count: Int64 { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `first`

```kestrel
public var first: Optional[&Slice[T]] { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `last`

```kestrel
public var last: Optional[&Slice[T]] { get }
```

_Defined in `lang/std/collections/views.ks`._

#### subscript `subscript`

```kestrel
public subscript(Int64) -> Slice[T] { ref }
```

Chunk `index`. Panics when out of range.

_Defined in `lang/std/collections/views.ks`._

#### function `toOwned`

```kestrel
public func toOwned() -> Array[Array[T]]
```

Copies every chunk into an owned array.

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = &Slice[T]
```

_Defined in `lang/std/collections/views.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = ChunksIterator[T]
```

_Defined in `lang/std/collections/views.ks`._

#### function `iter`

```kestrel
public func iter() -> ChunksIterator[T]
```

_Defined in `lang/std/collections/views.ks`._

## struct `DefaultHasher`

```kestrel
public struct DefaultHasher { /* private fields */ }
```

SipHash-1-3 (Aumasson & Bernstein): a keyed hash, so without the key an
attacker can't predict which inputs collide. This is what Rust and Swift
hash tables use by default, and it's the `Hasher` behind `Dictionary` and
`Set` unless they name another.

`DefaultHasher()` uses a random per-process key; `DefaultHasher(key0:key1:)`
takes an explicit 128-bit key and gives the reference SipHash-1-3 value
of the bytes written. It streams (split writes hash the same as one
write) and integers go through `write(uint64:)` as one word. It's
slower than `FastHasher`; pick that for trusted keys when hashing is
the bottleneck.

### Examples

```
var h = DefaultHasher();
"hello".hash(into: h);
let hash = h.finish();  // stable within a run, varies between runs
```

### Representation

The four SipHash state words, up to 7 pending bytes (`tail`,
little-endian) and the total byte count.

_Defined in `lang/std/collections/hashing.ks`._

### Members

#### initializer `Default`

```kestrel
public init()
```

A hasher keyed with this process's random key.

_Defined in `lang/std/collections/hashing.ks`._

#### initializer `init`

```kestrel
public init(key0: UInt64, key1: UInt64)
```

A hasher with an explicit 128-bit key (`key0` is its first 8 bytes,
little-endian).

_Defined in `lang/std/collections/hashing.ks`._

### Implements `Hasher`

#### function `finish`

```kestrel
public mutating func finish() -> UInt64
```

The last block (pending bytes, with the length's low byte on top),
then three finalization rounds.

_Defined in `lang/std/collections/hashing.ks`._

#### function `write`

```kestrel
public mutating func write(Slice[UInt8])
```

Tops up the pending word, compresses whole 8-byte little-endian
words straight from `bytes`, and keeps the remainder pending.

_Defined in `lang/std/collections/hashing.ks`._

#### function `write`

```kestrel
public mutating func write(uint64: UInt64)
```

The same as writing the value's 8 little-endian bytes: one
compression when no partial word is pending.

_Defined in `lang/std/collections/hashing.ks`._

### Implements `Defaultable`

## struct `Deque`

```kestrel
public struct Deque[T, A = GlobalAllocator] where A: Allocator { /* private fields */ }
```

A double-ended queue backed by a ring buffer with copy-on-write storage.

O(1) amortized `append`/`prepend`/`popLast`/`popFirst` and O(1)
random access by index. Storage is shared between copies until one
mutates, at which point the COW barrier fires.

### Examples

```
var d = Deque[Int64]();
d.append(1);
d.prepend(0);
d.append(2);
d.popFirst();  // .Some(0)
d.popLast();   // .Some(2)
```

### Representation

Holds a `CowBox[DequeStorage[T]]`. The storage is a `(ptr, len, cap,
head)` quad over a heap-allocated ring buffer.

### Memory Model

Reference-counted storage with copy-on-write value semantics via
`CowBox`. Copying a `Deque` is O(1); the first mutation on a shared
copy triggers a deep clone that linearizes the ring buffer.

### Guarantees

- `append`/`prepend` are O(1) amortized; growth is geometric.
- `popLast`/`popFirst` are O(1).
- Subscript access is O(1).
- Iteration order is front-to-back.

_Defined in `lang/std/collections/deque.ks`._

### Members

#### initializer `Empty`

```kestrel
public init() where A: Defaultable
```

Creates an empty deque with no allocation.

No heap memory is allocated until the first `append` or
`prepend`. Use `Deque(capacity:)` to pre-allocate when the
expected size is known.

##### Examples

```
var d = Deque[Int64]();
d.isEmpty;  // true
```

_Defined in `lang/std/collections/deque.ks`._

#### initializer `From Iterable`

```kestrel
public init[I](from: I) where I: Iterable, I: not Static, I.Item == T, A: Defaultable
```

Creates a deque by collecting every element from an iterable.

Elements are appended via `append`, so iteration order of the
source is preserved as front-to-back order in the deque.

##### Examples

```
let d = Deque[Int64](from: 1..<5);
d.count;  // 4
d.first;  // .Some(1)
d.last;   // .Some(4)
```

_Defined in `lang/std/collections/deque.ks`._

#### subscript `Indexed`

```kestrel
public subscript(Int64) -> T { ref mutating ref }
```

O(1) random access by logical index.

Logical index 0 is the front element, `count - 1` is the back.
The ring-buffer offset is computed internally. Both get and set
are O(1).

##### Errors

Panics with `"Deque: index out of bounds"` when `index < 0` or
`index >= count`.

##### Examples

```
var d = Deque[Int64](from: [10, 20, 30]);
d(0);  // 10
d(2);  // 30
d(1) = 99;
d(1);  // 99
```

_Defined in `lang/std/collections/deque.ks`._

#### initializer `With Allocator`

```kestrel
public init(allocator: A)
```

An empty deque whose buffer will come from `allocator`. Nothing is
allocated until the first push.

##### Examples

```
var arena = ArenaAllocator();
var d = Deque[Int64, ArenaAllocator](allocator: arena);
d.append(1);  // allocated from the arena
```

_Defined in `lang/std/collections/deque.ks`._

#### initializer `With Capacity`

```kestrel
public init(capacity: Int64) where A: Defaultable
```

Creates an empty deque with at least `capacity` slots reserved.

Allocates a ring buffer that can hold `capacity` elements before
needing to grow. Passing 0 is equivalent to `Deque()`.

##### Examples

```
var d = Deque[Int64](capacity: 100);
d.count;  // 0
d.capacity;  // 100
```

_Defined in `lang/std/collections/deque.ks`._

#### initializer `With Capacity And Allocator`

```kestrel
public init(capacity: Int64, allocator: A)
```

An empty deque with room for `capacity` elements, allocated from
`allocator`. Panics on allocation failure.

_Defined in `lang/std/collections/deque.ks`._

#### field `allocator`

```kestrel
public var allocator: A { get }
```

The allocator this deque's buffer comes from.

_Defined in `lang/std/collections/deque.ks`._

#### function `append`

```kestrel
public mutating func append(T)
```

Appends `element` to the back of the deque. O(1) amortized.

Grows the ring buffer geometrically when full. The counterpart
for the front end is `prepend`.

##### Examples

```
var d = Deque[Int64]();
d.append(1);
d.append(2);
d.popFirst();  // .Some(1)
```

_Defined in `lang/std/collections/deque.ks`._

#### function `asSlices`

```kestrel
public func asSlices() -> (&Slice[T], &Slice[T])
```

Returns the two contiguous slices that make up the ring buffer.

If the buffer doesn't wrap, the first slice contains all elements
and the second is empty. If it wraps, the first slice covers
head-to-end and the second covers start-to-tail. Both lend the
deque's storage in place: nothing is copied, and they are only
valid until the deque next changes.

##### Examples

```
var d = Deque[Int64](from: [1, 2, 3]);
let (a, b) = d.asSlices();
// non-wrapping: a contains all 3 elements, b is empty
```

_Defined in `lang/std/collections/deque.ks`._

#### field `capacity`

```kestrel
public var capacity: Int64 { get }
```

Number of elements the buffer can hold without reallocating.

The deque automatically grows when `count` exceeds `capacity`,
so this is mainly useful for pre-sizing via `reserveCapacity()`.

##### Examples

```
var d = Deque[Int64](capacity: 16);
d.capacity;  // 16
```

_Defined in `lang/std/collections/deque.ks`._

#### function `clear`

```kestrel
public mutating func clear()
```

Removes all elements, retaining allocated capacity.

After calling `clear()`, `count` is 0 and `head` resets to 0, but
the buffer stays allocated so subsequent pushes avoid reallocation.

##### Examples

```
var d = Deque[Int64](from: [1, 2, 3]);
d.clear();
d.isEmpty;  // true
```

_Defined in `lang/std/collections/deque.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

Number of elements in the deque.

##### Examples

```
let d = Deque[Int64](from: [1, 2, 3]);
d.count;  // 3
```

_Defined in `lang/std/collections/deque.ks`._

#### field `first`

```kestrel
public var first: Optional[&T] { get }
```

Lends the front element without removing it, or `.None` if empty.

O(1). The removing counterpart is `popFirst()`.

##### Examples

```
let d = Deque[Int64](from: [10, 20, 30]);
d.first;  // .Some(10)
Deque[Int64]().first;  // .None
```

_Defined in `lang/std/collections/deque.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

True when the deque contains no elements.

##### Examples

```
Deque[Int64]().isEmpty;  // true
Deque[Int64](from: [1]).isEmpty;  // false
```

_Defined in `lang/std/collections/deque.ks`._

#### field `last`

```kestrel
public var last: Optional[&T] { get }
```

Lends the back element without removing it, or `.None` if empty.

O(1). The removing counterpart is `popLast()`.

##### Examples

```
let d = Deque[Int64](from: [10, 20, 30]);
d.last;  // .Some(30)
Deque[Int64]().last;  // .None
```

_Defined in `lang/std/collections/deque.ks`._

#### function `popFirst`

```kestrel
public mutating func popFirst() -> T?
```

Removes and returns the front element, or `.None` if empty. O(1).

Advances the ring-buffer head by one slot. The non-removing mirror
is `first`. The back-end counterpart is `popLast()`.

##### Examples

```
var d = Deque[Int64](from: [1, 2, 3]);
d.popFirst();  // .Some(1)
d.popFirst();  // .Some(2)
d.popFirst();  // .Some(3)
d.popFirst();  // .None
```

_Defined in `lang/std/collections/deque.ks`._

#### function `popLast`

```kestrel
public mutating func popLast() -> T?
```

Removes and returns the back element, or `.None` if empty. O(1).

Retracts the logical tail by one slot. The non-removing mirror
is `last`. The front-end counterpart is `popFirst()`.

##### Examples

```
var d = Deque[Int64](from: [1, 2, 3]);
d.popLast();  // .Some(3)
d.popLast();  // .Some(2)
d.popLast();  // .Some(1)
d.popLast();  // .None
```

_Defined in `lang/std/collections/deque.ks`._

#### function `prepend`

```kestrel
public mutating func prepend(T)
```

Prepends `element` to the front of the deque. O(1) amortized.

Grows the ring buffer geometrically when full. The counterpart
for the back end is `append`.

##### Examples

```
var d = Deque[Int64]();
d.prepend(1);
d.prepend(0);
d.popFirst();  // .Some(0)
```

_Defined in `lang/std/collections/deque.ks`._

#### function `reserveCapacity`

```kestrel
public mutating func reserveCapacity(Int64)
```

Ensures the buffer can hold at least `capacity` elements without
reallocating.

If the current capacity already meets or exceeds `minimumCapacity`, this
is a no-op. Otherwise the ring buffer is reallocated and
linearized. Useful before a burst of `append`/`prepend` calls
when the final size is known in advance.

##### Examples

```
var d = Deque[Int64]();
d.reserveCapacity(100);
```

_Defined in `lang/std/collections/deque.ks`._

#### subscript `subscript`

```kestrel
public subscript(checked: Int64) -> T? { ref mutating ref }
```

Like `d(index)`, but the place may not exist: `.None` instead of a
panic when out of range. `if let .Some(&mutating v) = d(checked: i)`
writes in place.

##### Examples

```
var d = Deque[Int64](from: [10, 20]);
d(checked: 1);  // .Some(20)
d(checked: 5);  // .None
```

_Defined in `lang/std/collections/deque.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = T
```

`Iterable` element type.

_Defined in `lang/std/collections/deque.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = DequeIterator[T]
```

`Iterable` iterator type.

_Defined in `lang/std/collections/deque.ks`._

#### function `iter`

```kestrel
public func iter() -> DequeIterator[T]
```

Returns an iterator that yields elements front-to-back.

The iterator walks the ring buffer from `head` through `count`
elements, wrapping around the buffer boundary transparently.

##### Examples

```
var d = Deque[Int64](from: [10, 20, 30]);
for x in d {
    // yields 10, 20, 30
}
```

_Defined in `lang/std/collections/deque.ks`._

### Implements `Cloneable`

#### function `clone`

```kestrel
public func clone() -> Deque[T, A]
```

Returns a shallow copy of this deque. O(1).

The `CowBox` storage is shared until either copy mutates, at
which point the COW barrier fires a deep clone that linearizes
the ring buffer.

##### Examples

```
let d = Deque[Int64](from: [1, 2, 3]);
var d2 = d.clone();
d2.append(4);
d.count;   // 3 -- original unchanged
d2.count;  // 4
```

_Defined in `lang/std/collections/deque.ks`._

## struct `DequeIterator`

```kestrel
public struct DequeIterator[T] { /* private fields */ }
```

Iterator over a `Deque[T]`, walking the ring buffer from head through
`remaining` elements.

Created by `Deque.iter()`. Yields elements front-to-back, wrapping
around the ring buffer boundary transparently.

### Representation

Holds a raw pointer into the deque's ring buffer, the buffer
capacity, the current physical position, and a remaining-element
count. Does not own the storage.

_Defined in `lang/std/collections/deque.ks`._

### Members

#### initializer `From Fields`

```kestrel
public init(ptr: Pointer[T], cap: Int64, pos: Int64, remaining: Int64)
```

Constructs an iterator from the ring buffer's raw state.

Called internally by `Deque.iter()`.

_Defined in `lang/std/collections/deque.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = T
```

`Iterator` element type.

_Defined in `lang/std/collections/deque.ks`._

#### function `next`

```kestrel
public mutating func next() -> T?
```

Advances the iterator and returns the next element, or `.None`
when all elements have been consumed.

Handles the ring-buffer wrap-around: when `pos` reaches `cap` it
resets to 0.

##### Examples

```
var d = Deque[Int64](from: [10, 20]);
var it = d.iter();
it.next();  // .Some(10)
it.next();  // .Some(20)
it.next();  // .None
```

_Defined in `lang/std/collections/deque.ks`._

## struct `Dictionary`

```kestrel
public struct Dictionary[K, V, H = DefaultHasher, A = GlobalAllocator] where K: Hashable, H: Hasher, H: Defaultable, A: Allocator { /* private fields */ }
```

An unordered hash map keyed by any `K: Hashable`, parameterized over the
hasher type `H` (defaults to `DefaultHasher`).

Uses open addressing with linear probing and a 75% load-factor
threshold for resizes; capacity always grows to the next power of
two. Storage is reference-counted with copy-on-write, so copying a
`Dictionary` is O(1) and only the next mutation pays for the deep
clone. Iteration order is unspecified and may change between
versions or after any mutation. For ordered alternatives consider
keeping an ordered key list separately; for set-only behavior see
`Set`.

### Examples

```
var ages: [String: Int64] = [:];
ages("Alice") = 30;
ages("Bob")   = 25;

ages("Alice");                // Some(30)
ages("Carol", default: 0);    // 0

for (name, age) in ages.iter() { ... }
let sum = ages.values.iter().sum();
```

### Hashing

Each slot's control byte keeps 7 bits of its key's hash, so a probe
compares keys only on a tag match. Resizes rehash the keys. The
default hasher, `DefaultHasher`, is SipHash-1-3 with
a random per-process key, so iteration order differs between runs. For
trusted keys, `Dictionary[K, V, FastHasher]` is faster and has the same
order on every run.

### Capacity & Reallocation

`count` is live entries; `capacity` is total slots. The table
resizes (doubling capacity, starting from 8) once `count` reaches
75% of `capacity`. Use `reserveCapacity(...)` to pre-grow and
`shrinkToFit()` to release excess.

### Representation

One field: a `CowBox[DictionaryStorage[K, V, A]]` over one heap block
of entry slots and control bytes (see TABLE LAYOUT).

### Memory Model

Reference-counted storage with copy-on-write *value* semantics.
Copying a `Dictionary` is O(1) and shares the table; the
next mutation on a shared dictionary triggers `makeUnique()`,
which deep-clones via `DictionaryStorage.clone()` so the mutation
is invisible to other copies.

### Guarantees

- Every key satisfies `K: Hashable`. A lookup or insert hashes the
  key once; a resize hashes every live key again.
- `count <= capacity * 3 / 4` after every mutation (the resize
  threshold).
- Removing a key leaves a tombstone; lookups still
  work but tombstones reduce effective capacity until the next
  resize.
- Iteration order is **not** specified.

_Defined in `lang/std/collections/dictionary.ks`._

### Members

#### initializer `Empty`

```kestrel
public init() where A: Defaultable
```

Creates an empty dictionary with no allocation.

Capacity starts at zero; the first insert allocates the smallest
table (currently 8 slots). For pre-sized creation use
`init(capacity:)`.

##### Examples

```
var d = Dictionary[String, Int64]();
d.count;     // 0
d.capacity;  // 0
```

_Defined in `lang/std/collections/dictionary.ks`._

#### initializer `From Pairs`

```kestrel
public init[I](from: I) where I: Iterable, I: not Static, I.Item == (K, V), A: Defaultable
```

Creates a dictionary by inserting every `(key, value)` pair
produced by an iterable.

Last write wins for duplicate keys. For a panic-on-duplicate
variant use `init(uniquePairs:)`. Capacity grows
geometrically as inserts arrive — for sized sources, follow up
with `shrinkToFit()` if memory matters.

##### Examples

```
let pairs = [("a", 1), ("b", 2)];
let dict = Dictionary(from: pairs);              // ["a": 1, "b": 2]
let dups = Dictionary(from: [("a", 1), ("a", 2)]);  // ["a": 2] — later wins
```

_Defined in `lang/std/collections/dictionary.ks`._

#### initializer `Grouping`

```kestrel
public init[I, E](grouping: I, by: (E) -> K) where I: Iterable, I: not Static, I.Item == E, V == Array[E], A: Defaultable
```

Buckets each element of an iterable into an array under the key
derived from `keyFunc`.

The value type is constrained to `Array[E]`: each bucket
accumulates the elements that mapped to it, in insertion order
within that bucket. Useful for building "index-by" tables from a
flat collection. The `keyFunc` runs once per element.

##### Examples

```
let words = ["apple", "apricot", "banana", "blueberry"];
let grouped = Dictionary(grouping: words) { (w) in w.chars.first.unwrap() };
// ["a": ["apple", "apricot"], "b": ["banana", "blueberry"]]

let nums = [1, 2, 3, 4, 5];
let parity = Dictionary(grouping: nums) { (n) in n % 2 };
// [0: [2, 4], 1: [1, 3, 5]]
```

_Defined in `lang/std/collections/dictionary.ks`._

#### subscript `Lookup`

```kestrel
public subscript(K) -> V? { ref set mutating ref }
```

The value stored for `key`, in place, or `.None` when absent.

Reads lend `Optional[&V]` (a binding copies it out); a `&mutating`
payload binder updates the stored value in place with one lookup.
Assigning a value inserts or replaces it, and assigning `null`
removes the key. Compound assignment (`dict(k) += 1`) is rejected,
since the key may be missing: use `dict(key, default: v) += 1`.

##### Examples

```
var dict = ["a": 1, "b": 2];
dict("a");           // Some(1)
dict("z");           // None
dict("z") = 26;      // inserts "z": 26
dict("b") = null;    // removes "b"
if let .Some(&mutating v) = dict("a") { v += 10; }  // "a": 11
```

_Defined in `lang/std/collections/dictionary.ks`._

#### initializer `Unique Keys`

```kestrel
public init[I](uniquePairs: I) where I: Iterable, I: not Static, I.Item == (K, V), A: Defaultable
```

Creates a dictionary from key-value pairs, panicking on any
duplicate key.

Use this when duplicate keys would indicate a bug in upstream
data; for last-write-wins semantics use `init(from:)`. Each pair
triggers a `contains` check before insertion, so it's slower
than `init(from:)` for large inputs.

##### Errors

Panics with `"Dictionary(uniquePairs:): duplicate key"`
the first time `pairs` yields a key already in the dictionary.

##### Examples

```
let dict = Dictionary(uniquePairs: [("a", 1), ("b", 2)]);
Dictionary(uniquePairs: [("a", 1), ("a", 2)]);
// PANIC: Dictionary(uniquePairs:): duplicate key
```

_Defined in `lang/std/collections/dictionary.ks`._

#### subscript `Unwrap`

```kestrel
public subscript(unwrap: K) -> V { ref mutating ref }
```

The value for `key`, in place, panicking when the key is absent.

Use when absence is a bug. Reads lend `&V` and writes update the
stored value in place; assigning to a missing key panics too, so
insert with `insert(key, value)` or `dict(key, default: v)`.

##### Errors

Panics with `"Dictionary subscript(unwrap:): key not found"` when
the key is absent.

##### Examples

```
var dict = ["a": 1, "b": 2];
dict(unwrap: "a");       // 1
dict(unwrap: "a") += 1;  // "a": 2
dict(unwrap: "z");       // PANIC: key not found
```

_Defined in `lang/std/collections/dictionary.ks`._

#### initializer `With Allocator`

```kestrel
public init(allocator: A)
```

An empty dictionary whose table will come from `allocator`. Nothing
is allocated until the first insert.

##### Examples

```
var arena = ArenaAllocator();
var d = Dictionary[String, Int64, DefaultHasher, ArenaAllocator](allocator: arena);
d.insert("a", 1);  // allocated from the arena
```

_Defined in `lang/std/collections/dictionary.ks`._

#### initializer `With Capacity`

```kestrel
public init(capacity: Int64) where A: Defaultable
```

Creates an empty dictionary sized to hold at least the requested
number of entries without resizing.

The actual allocated capacity is the next power of two `>= capacity`
(minimum 8). A non-positive `capacity` behaves like `init()` (no
allocation). Panics on allocation failure.

##### Examples

```
var d = Dictionary[String, Int64](capacity: 100);
d.capacity;   // 128 (next power of two)
d.count;      // 0
```

_Defined in `lang/std/collections/dictionary.ks`._

#### initializer `With Capacity And Allocator`

```kestrel
public init(capacity: Int64, allocator: A)
```

An empty dictionary with room for at least `capacity` entries before
growing, allocated from `allocator`.

_Defined in `lang/std/collections/dictionary.ks`._

#### subscript `With Default`

```kestrel
public subscript(K, default: V) -> V { get mutating ref }
```

The value for `key`, or `defaultValue` when absent.

Reading never stores the default. Writing inserts `defaultValue`
first when the key is missing, then updates the stored value in
place, so `counts(word, default: 0) += 1` is one lookup.

##### Examples

```
var dict = ["a": 1];
dict("z", default: 0);       // 0, nothing stored
dict("z", default: 0) += 5;  // inserts "z": 5
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `all`

```kestrel
public func all(where: some (K, V) -> Bool) -> Bool
```

`true` when every entry satisfies `predicate(key, value)`
(vacuously true for empty).

Short-circuits on the first failure. Dual of `any(where:)`.

##### Examples

```
["a": 2, "b": 4].all { (k, v) in v % 2 == 0 };  // true
["a": 1, "b": 2].all { (k, v) in v % 2 == 0 };  // false
[:].all { (k, v) in false };                    // true (vacuous)
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `allKeys`

```kestrel
public func allKeys(of: V) -> Array[K] where K: Hashable, V: Equatable, H: Hasher, H: Defaultable
```

Returns every key whose value equals `value`.

O(capacity), allocates an `Array[K]`. Result order matches
bucket layout and is therefore unspecified. Empty array if no
matches.

##### Examples

```
["a": 1, "b": 2, "c": 1].allKeys(of: 1);  // ["a", "c"]  — order unspecified
["a": 1].allKeys(of: 99);                  // []
```

_Defined in `lang/std/collections/dictionary.ks`._

#### field `allocator`

```kestrel
public var allocator: A { get }
```

The allocator this dictionary's table comes from.

_Defined in `lang/std/collections/dictionary.ks`._

#### function `any`

```kestrel
public func any(where: some (K, V) -> Bool) -> Bool
```

`true` when at least one entry satisfies `predicate(key, value)`.

Alias for `contains(where:)` — the two names exist so
predicate-style code reads naturally regardless of context.
Short-circuits on the first match.

##### Examples

```
["a": 1, "b": 5].any { (k, v) in v > 3 };  // true
[:].any { (k, v) in true };                // false (empty)
```

_Defined in `lang/std/collections/dictionary.ks`._

#### field `capacity`

```kestrel
public var capacity: Int64 { get }
```

Total slots in the table — always `>= count`. Read-only.

Resizes (doubling) trigger when `count` reaches 75% of
`capacity`. Tombstones count against the threshold even though
they don't count toward `count`. The actual value after
`init(capacity:)` rounds up to the next power of two.

##### Examples

```
let d = Dictionary[String, Int64](capacity: 100);
d.capacity;  // 128
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `clear`

```kestrel
public mutating func clear()
```

Removes every entry, leaving the table allocated and every slot
empty.

O(capacity). The buffer is kept so subsequent inserts don't
reallocate; follow with `shrinkToFit()` to release it.

##### Examples

```
var dict = ["a": 1, "b": 2];
dict.clear();    // dict = [:]
dict.capacity;   // unchanged
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `compactMapValues`

```kestrel
public func compactMapValues[U]((V) -> U?) -> Dictionary[K, U, H]
```

Returns a new dictionary with each value run through `transform`;
entries whose `transform(value)` is `None` are dropped.

Useful for parse-or-skip patterns. The result is unsized at
construction (since the final count isn't known until the
pass completes); for fixed transforms that always succeed,
`mapValues(...)` avoids the allocation policy difference.

##### Examples

```
let dict = ["a": "1", "b": "two", "c": "3"];
let parsed = dict.compactMapValues { (s) in Int64.parse(s) };
// ["a": 1, "c": 3] — "two" failed to parse
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `contains`

```kestrel
public func contains(K) -> Bool
```

`true` if `key` is present in the dictionary.

Wraps `findEntry`. For value-based search use the `V: Equatable`
extension's `containsValue(value:)`.

##### Examples

```
["a": 1, "b": 2].contains("a");  // true
["a": 1, "b": 2].contains("z");  // false
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `contains`

```kestrel
public func contains(where: some (K, V) -> Bool) -> Bool
```

`true` if any entry satisfies `predicate(key, value)`.

Linear scan; short-circuits on the first match. `false` for
empty dictionaries. The aliased shape `any(satisfy:)` exists
for symmetry with `Array`.

##### Examples

```
["a": 1, "b": 5].contains { (k, v) in v > 3 };  // true
["a": 1, "b": 2].contains { (k, v) in v > 3 };  // false
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `containsValue`

```kestrel
public func containsValue(V) -> Bool where K: Hashable, V: Equatable, H: Hasher, H: Defaultable
```

`true` if any entry's value equals `value`.

O(capacity) — every bucket is inspected because the dictionary
is keyed on `K`, not `V`. For `O(1)` checks against a small
set of values, build a `Set[V]` instead.

##### Examples

```
["a": 1, "b": 2].containsValue(2);  // true
["a": 1, "b": 2].containsValue(5);  // false
```

_Defined in `lang/std/collections/dictionary.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

Number of live entries. Read-only; O(1).

Excludes tombstones — `count` only reflects what
`iter()`/`contains(...)` would see.

##### Examples

```
["a": 1, "b": 2].count;  // 2
[:].count;               // 0
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `countItems`

```kestrel
public func countItems(where: some (K, V) -> Bool) -> Int64
```

Returns the number of entries for which
`predicate(key, value)` is true.

Linear scan, no short-circuit. For just a presence check use
`any(where:)`; for a yes/no on every entry,
`all(where:)`.

##### Examples

```
["a": 1, "b": 2, "c": 3].countItems { (k, v) in v > 1 };  // 2
[:].countItems { (k, v) in true };                        // 0
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `deepClone`

```kestrel
public func deepClone() -> Dictionary[K, V, H, A] where K: Hashable, H: Hasher, H: Defaultable
```

Returns a fully-detached copy of the dictionary, with no shared
storage.

Walks every bucket and re-inserts the live entries into a
freshly-sized table. Use over `clone()` when you specifically
want to avoid the lazy COW share — for example, before passing
the copy to another thread or system that might race with
further mutations.

##### Examples

```
let a = ["x": [1, 2, 3]];
let b = a.deepClone();  // fully independent copy
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `filter`

```kestrel
public func filter(where: some (K, V) -> Bool) -> Dictionary[K, V, H, A]
```

Returns a new dictionary containing only entries for which
`predicate(key, value)` is true.

Non-mutating mirror of `retain(where:)`. Allocates a fresh
dictionary; for in-place filtering use `retain` or
`removeAll(where:)`.

##### Examples

```
let dict = ["a": 1, "b": 2, "c": 3];
let big = dict.filter { (k, v) in v > 1 };  // ["b": 2, "c": 3]
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `find`

```kestrel
public func find(where: some (K, V) -> Bool) -> Optional[(&K, &V)]
```

Lends *some* entry matching `predicate(key, value)`, or `None`.

"First" is determined by bucket order, which is hash-dependent
and unspecified — treat the result as arbitrary among matching
entries. Short-circuits on the first match.

##### Examples

```
let dict = ["a": 1, "b": 5, "c": 3];
dict.find { (k, v) in v > 2 };  // Some entry with v > 2
dict.find { (k, v) in v > 99 }; // None
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `firstKey`

```kestrel
public func firstKey(of: V) -> K? where K: Hashable, V: Equatable, H: Hasher, H: Defaultable
```

Returns *some* key mapping to `value`, or `None`.

O(capacity); short-circuits on the first match. "First" is
determined by bucket order and is unspecified — for an
exhaustive list use `allKeys(of:)`.

##### Examples

```
["a": 1, "b": 2].firstKey(of: 2);  // Some("b")
["a": 1, "b": 2].firstKey(of: 5);  // None
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `insert`

```kestrel
public mutating func insert(K, V) -> V?
```

Inserts `(key, value)`, replacing any existing entry for `key`,
and returns the old value (or `None`) on update.

Triggers `ensureCapacity()` and may resize before the insert
lands. The cached hash is computed once here. To update a value in
place use `if let .Some(&mutating v) = dict(key)` or
`dict(key, default: v) += …`.

##### Examples

```
var dict = ["a": 1];
dict.insert("b", 2);  // None;     dict = ["a": 1, "b": 2]
dict.insert("a", 9);  // Some(1);  dict = ["a": 9, "b": 2]
```

_Defined in `lang/std/collections/dictionary.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

`true` when the dictionary holds no live entries; equivalent to
`count == 0`.

Reads more naturally than the comparison.

##### Examples

```
[:].isEmpty;           // true
["a": 1].isEmpty;      // false
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `keyAt`

```kestrel
internal func keyAt(consuming Int64) -> Optional[&K]
```

Lends the key in slot `slot`, or `.None` for an empty or deleted
slot, or one out of range.

_Defined in `lang/std/collections/dictionary.ks`._

#### field `keys`

```kestrel
public var keys: KeysView[K, V, A] { get }
```

Lazy view of the dictionary's keys, iterable in unspecified
order.

Constructing the view is O(1) — it holds a share of the storage
and skips empty/deleted slots during iteration. Like `iter()`,
it sees the keys as they were when the view was made.

##### Examples

```
let dict = ["a": 1, "b": 2, "c": 3];
for key in dict.keys { print(key) }
let keyArray = Array(from: dict.keys);
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `mapValues`

```kestrel
public func mapValues[U]((V) -> U) -> Dictionary[K, U, H]
```

Returns a new dictionary with each value run through `transform`,
keys unchanged.

Pre-sized to `self.capacity` so the first build avoids
resizing. The result's value type can change (`V → U`); for a
version that drops `None` results see `compactMapValues(...)`.

##### Examples

```
let dict = ["a": 1, "b": 2];
let doubled = dict.mapValues { (v) in v * 2 };
// ["a": 2, "b": 4]
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `merge`

```kestrel
public mutating func merge(Dictionary[K, V, H, A], uniquingKeysWith: some (V, V) -> V)
```

Merges every entry of `other` into `self`, calling `combine`
to resolve key collisions.

`combine(existing, incoming)` is invoked exactly once per
collision — pick one, return both summed, or use `(_, new)` for
last-write-wins. New keys are inserted directly. For a
non-mutating variant use `merging(...)`.

##### Examples

```
var a = ["x": 1, "y": 2];
let b = ["y": 20, "z": 30];
a.merge(b) { (old, new) in old + new };
// a == ["x": 1, "y": 22, "z": 30]
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `merge`

```kestrel
public mutating func merge[I](from: I, uniquingKeysWith: some (V, V) -> V) where I: Iterable, I: not Static, I.Item == (K, V)
```

Merges every `(key, value)` pair from an arbitrary iterable into
`self`, calling `combine` on collisions.

Same semantics as `merge(...)` but accepts any iterable of
pairs — useful for arrays of tuples, generator output, or
streamed sources.

##### Examples

```
var dict = ["a": 1];
dict.merge(from: [("b", 2), ("c", 3)]) { (_, new) in new };
// dict == ["a": 1, "b": 2, "c": 3]
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `merging`

```kestrel
public func merging(Dictionary[K, V, H, A], uniquingKeysWith: some (V, V) -> V) -> Dictionary[K, V, H, A]
```

Returns a new dictionary that is `self` merged with `other`,
resolving collisions via `combine`.

Non-mutating mirror of `merge(...)`. Internally clones via COW
(cheap until the next mutation) and merges into the copy.

##### Examples

```
let a = ["x": 1, "y": 2];
let b = ["y": 20, "z": 30];
let merged = a.merging(b) { (_, new) in new };
// merged == ["x": 1, "y": 20, "z": 30]
// a is unchanged
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `remove`

```kestrel
public mutating func remove(K) -> V?
```

Removes `key` and returns its value, or `None` if absent.

Leaves a tombstone in the key's slot so existing
probe chains stay intact. Tombstones are reclaimed by the next
resize. Triggers COW only when an entry is actually removed.

##### Examples

```
var dict = ["a": 1, "b": 2];
dict.remove("a");  // Some(1); dict = ["b": 2]
dict.remove("z");  // None;    dict unchanged
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `removeAll`

```kestrel
public mutating func removeAll(where: consuming some (K, V) -> Bool)
```

Removes every entry for which `predicate(key, value)` is true.

Inverse of `retain(where:)`; implemented as `retain` over
the negated predicate. Same tombstone caveat applies — consider
`shrinkToFit()` after large removals.

##### Examples

```
var dict = ["a": 1, "b": 2, "c": 3];
dict.removeAll { (k, v) in v < 2 };  // ["b": 2, "c": 3]
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `removeEntry`

```kestrel
public mutating func removeEntry(K) -> (K, V)?
```

Removes `key` and returns the *stored* `(key, value)` pair, or
`None` if absent.

Like `remove(...)`, but also hands back the stored key — useful
when key equality is coarser than identity (the stored key may
differ from the probe). Same tombstone/COW behaviour as
`remove(...)`.

##### Examples

```
var dict = ["a": 1, "b": 2];
dict.removeEntry("a");  // Some(("a", 1)); dict = ["b": 2]
dict.removeEntry("z");  // None;           dict unchanged
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `reserveCapacity`

```kestrel
public mutating func reserveCapacity(Int64)
```

Grows the table so at least `minimumCapacity` entries
fit without resizing.

No-op when current capacity already suffices. The actual new
capacity rounds up to the next power of two and accounts for
the 75% load factor (so target = `nextPowerOfTwo(min * 4 / 3)`).
The opposite operation is `shrinkToFit()`.

##### Examples

```
var dict = Dictionary[String, Int64]();
dict.reserveCapacity(1000);
// No reallocations for the first ~750 inserts.
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `retain`

```kestrel
public mutating func retain(where: some (K, V) -> Bool)
```

Keeps only entries for which `predicate(key, value)` is true.

One pass over the slots, dropping entries in place. Each removal
leaves a tombstone — call `shrinkToFit()`
afterwards if you've removed a large fraction. The mirror is
`removeAll(where:)`.

##### Examples

```
var dict = ["a": 1, "b": 2, "c": 3];
dict.retain { (k, v) in v > 1 };  // ["b": 2, "c": 3]
```

_Defined in `lang/std/collections/dictionary.ks`._

#### function `shrinkToFit`

```kestrel
public mutating func shrinkToFit()
```

Reduces capacity to the smallest power of two that still
satisfies the load factor for the current `count`.

Frees excess memory and reclaims tombstone space (the resize
rebuilds the table without them). Empty dictionaries fall
through to `clear()`. No-op when the table is already at the
minimum acceptable capacity.

##### Examples

```
var dict = Dictionary[String, Int64](capacity: 1000);
dict("a") = 1;
dict.shrinkToFit();  // capacity drops from 1024 to 8
```

_Defined in `lang/std/collections/dictionary.ks`._

#### field `slotCount`

```kestrel
internal var slotCount: Int64 { get }
```

Number of slots, for slot-wise key scans (`Set`).

_Defined in `lang/std/collections/dictionary.ks`._

#### function `sumValues`

```kestrel
public func sumValues() -> V where K: Hashable, V: Addable, V.Output == V, V: Defaultable, H: Hasher, H: Defaultable
```

Returns the sum of every value, starting from `V()` (the
default-constructed zero).

Empty dictionaries return `V()` — for `Int64` that's `0`, for
`String` that's `""`, etc. Linear in `count`.

##### Examples

```
["a": 1, "b": 2, "c": 3].sumValues();  // 6
[:].sumValues();                        // 0 — V's default
```

_Defined in `lang/std/collections/dictionary.ks`._

#### field `values`

```kestrel
public var values: ValuesView[K, V, A] { get }
```

Lazy view of the dictionary's values, iterable in unspecified
order.

Same iteration order as `keys` — the two views walk the
slots in lockstep, so `zip(dict.keys, dict.values)` yields
pairs equivalent to `dict.iter()`. Holds a share of the
storage, like `keys`.

##### Examples

```
let dict = ["a": 1, "b": 2, "c": 3];
for value in dict.values { print(value) }
let sum = dict.values.iter().sum();  // 6
```

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = (K, V)
```

`Iterable` element type — a `(key, value)` tuple.

_Defined in `lang/std/collections/dictionary.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = DictionaryIterator[K, V, A]
```

Concrete iterator type returned by `iter()`.

_Defined in `lang/std/collections/dictionary.ks`._

#### function `iter`

```kestrel
public func iter() -> DictionaryIterator[K, V, A]
```

Returns a `DictionaryIterator[K, V, A]` over the live entries.

Order is unspecified and may change between mutations. The
iterator holds a share of the storage, so it sees the entries as
they were when `iter()` was called; mutating the dictionary while
iterating copies the table first. For key- or value-only
iteration, use `keys.iter()` / `values.iter()`.

##### Examples

```
for (k, v) in dict.iter() { ... }
let entries = Array(from: dict);
```

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `Cloneable`

#### function `clone`

```kestrel
public func clone() -> Dictionary[K, V, H, A]
```

Returns a `Dictionary` sharing the same storage; the deep copy
is deferred until either side mutates.

O(1) — just bumps the storage `RcBox`'s refcount. The first
mutation on either side triggers `makeUnique()`, which
deep-clones via `DictionaryStorage.clone()`. For an immediate
deep copy use `deepClone()` (defined in the unconditional
extension below).

##### Examples

```
let a: [String: Int64] = ["x": 1];
var b = a.clone();  // O(1), shares storage
b("y") = 2;         // b deep-copies here; a is unchanged
```

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `Hashable`

_Conditional: `where K: Hashable, V: Hashable, H: Hasher, H: Defaultable`._

#### function `hash`

```kestrel
public func hash[H2](into: mutating H2) where H2: Hasher, K: Hashable, V: Hashable, H: Hasher, H: Defaultable
```

Order-independent hash: hashes each `(key, value)` entry with a
fresh hasher (key then value) and combines the per-entry digests
with a commutative (wrapping) sum, then feeds the count and the
combined sum into `hasher`.

Consistent with `Equatable`: equal dictionaries produce equal
hashes.

##### Examples

```
var h = DefaultHasher();
["a": 1, "b": 2].hash(into: h);  // same digest as ["b": 2, "a": 1]
```

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `Equatable`

_Conditional: `where K: Hashable, V: Equatable, H: Hasher, H: Defaultable`._

#### function `isEqual`

```kestrel
public func isEqual(to: Dictionary[K, V, H, A]) -> Bool where K: Hashable, V: Equatable, H: Hasher, H: Defaultable
```

Order-independent equality: dictionaries are equal iff they have
the same `count` and every key in `self` is present in `other`
with an equal value.

Short-circuits on the first mismatch. Insertion order does not
matter — only the multiset of `(key, value)` pairs does.

##### Examples

```
["a": 1, "b": 2].isEqual(to: ["b": 2, "a": 1]);  // true
["a": 1].isEqual(to: ["a": 2]);                  // false
["a": 1].isEqual(to: [:]);                       // false
```

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `Formattable`

_Conditional: `where K: Hashable, K: Formattable, V: Formattable, H: Hasher, H: Defaultable`._

#### function `format`

```kestrel
public func format(into: mutating some Formatter, FormatOptions) where K: Hashable, K: Formattable, V: Formattable, H: Hasher, H: Defaultable
```

Renders the dictionary as `"{" + entries.joined(by: ", ") + "}"`,
passing `options` to each key and value's `format`.

##### Examples

```
["a": 1, "b": 2].format();  // "{a: 1, b: 2}"  — order unspecified
Dictionary[String, Int64]().format();  // "{}"
"\(["a": 1, "b": 2])";      // "{a: 1, b: 2}"  via interpolation
```

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `_ExpressibleByDictionaryLiteral`

_Conditional: `where K: Hashable, H: Hasher, H: Defaultable, A: Defaultable`._

#### typealias `Key`

```kestrel
type Key = K where K: Hashable, H: Hasher, H: Defaultable, A: Defaultable
```

Key type for the literal protocol — matches `K`.

_Defined in `lang/std/collections/dictionary.ks`._

#### typealias `Value`

```kestrel
type Value = V where K: Hashable, H: Hasher, H: Defaultable, A: Defaultable
```

Value type for the literal protocol — matches `V`.

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `ExpressibleByDictionaryLiteral`

_Conditional: `where K: Hashable, H: Hasher, H: Defaultable, A: Defaultable`._

### Implements `Defaultable`

_Conditional: `where K: Hashable, H: Hasher, H: Defaultable, A: Defaultable`._

## struct `DictionaryIterator`

```kestrel
public struct DictionaryIterator[K, V, A = GlobalAllocator] where A: Allocator { /* private fields */ }
```

Single-pass forward iterator over the `(key, value)` entries of a
`Dictionary[K, V, H, A]`.

Produced by `Dictionary.iter()`. Walks the slots once, skipping empty
and deleted ones, and yields each live entry as a tuple. Iteration
order matches slot layout, which depends on the hash and probe
sequence — treat it as unspecified. For key- or value-only views see
`KeysIterator` and `ValuesIterator`.

### Examples

```
let dict = ["a": 1, "b": 2];
var it = dict.iter();
it.next();  // Some(("a", 1))   — order is unspecified
it.next();  // Some(("b", 2))
it.next();  // None
```

### Representation

A share of the dictionary's storage, plus the current scan position.

### Memory Model

Holds a share of the dictionary's storage, like `ArrayIterator`. The
share keeps the table alive and marks it shared, so the iterator
sees the dictionary as it was when `iter()` was called: inserting into
or dropping the dictionary while iterating copies or releases the
dictionary's own table, never the one being read.

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = (K, V)
```

Element type yielded by `next()` — a `(key, value)` tuple.

_Defined in `lang/std/collections/dictionary.ks`._

#### function `next`

```kestrel
public mutating func next() -> (K, V)?
```

Advances the scan to the next live slot and returns its entry, or
`None` when no more remain. Once `None` is returned the iterator
stays exhausted.

##### Examples

```
var it = ["a": 1].iter();
it.next();  // Some(("a", 1))
it.next();  // None
```

_Defined in `lang/std/collections/dictionary.ks`._

## typealias `DictionaryTypeOperator`

```kestrel
public type DictionaryTypeOperator[K, V] = Dictionary[K, V, DefaultHasher]
```

Compiler-recognized type alias that lets `[K: V]` desugar to
`Dictionary[K, V, DefaultHasher]`.

Allows annotations like `let m: [String: Int64] = [:]` instead of
requiring the user to spell out `Dictionary[String, Int64]`. The
hasher is fixed to `DefaultHasher`; for custom hashers, write the
`Dictionary[...]` form explicitly.

### Examples

```
let counts: [String: Int64] = [:];
func tally(of words: [String: Int64]) -> Int64 { ... }
```

_Defined in `lang/std/collections/dictionary.ks`._

## typealias `FastHasher`

```kestrel
public type FastHasher = FoldHasher
```

The fast, unkeyed `Hasher`: currently `FoldHasher`. Name this for
"fast, not attack-resistant"; name `FoldHasher` to pin the algorithm.

_Defined in `lang/std/collections/hashing.ks`._

## struct `FoldHasher`

```kestrel
public struct FoldHasher { /* private fields */ }
```

foldhash's fast variant (Orson Peters, the default in Rust's
`hashbrown`), with its fixed seeds: a fast, unkeyed `Hasher` built on
the folded multiply (the 128-bit product of two words, its halves
XORed together). It passes SMHasher and gives the same values as the
Rust crate's `foldhash::fast::FixedState`.

Each `write(bytes:)` is absorbed as one block, so unlike `DefaultHasher`
splitting a write changes the hash; variable-length values end their
own input (`String` writes its length) to keep `["ab", "c"]` and
`["a", "bc"]` apart. Integers collect in a 128-bit buffer and are
folded in two at a time.

**Not adversarially safe.** It's unkeyed, so anyone who chooses the
keys can craft collisions, but hashes and iteration order are the same
on every run. Pick it for trusted keys where speed matters (internal
IDs, parser symbols): `Dictionary[K, V, FastHasher]`. The default,
`DefaultHasher`, is keyed SipHash.

### Examples

```
var h = FoldHasher();
"hello".hash(into: h);
let hash = h.finish();  // the same on every run

let ids: Dictionary[Int64, String, FoldHasher] = Dictionary();
```

### Representation

`accumulator` (the running digest) and the integer buffer: `spongeLo`
and `spongeHi` hold up to two pending words, `spongeLen` the bits used
(0, 64 or 128).

_Defined in `lang/std/collections/hashing.ks`._

### Members

#### initializer `Default`

```kestrel
public init()
```

A hasher with foldhash's fixed seed.

_Defined in `lang/std/collections/hashing.ks`._

### Implements `Hasher`

#### function `finish`

```kestrel
public mutating func finish() -> UInt64
```

Folds in any buffered words; otherwise the accumulator as is.

_Defined in `lang/std/collections/hashing.ks`._

#### function `write`

```kestrel
public mutating func write(Slice[UInt8])
```

Absorbs `bytes` as one block. Up to 16 bytes take one folded
multiply; longer inputs fold 16 or 64 bytes per step.

_Defined in `lang/std/collections/hashing.ks`._

#### function `write`

```kestrel
public mutating func write(uint64: UInt64)
```

Buffers the word; once two are pending they're folded in together.

_Defined in `lang/std/collections/hashing.ks`._

### Implements `Defaultable`

## struct `Heap`

```kestrel
public struct Heap[T, A = GlobalAllocator] where T: Comparable, A: Allocator { /* private fields */ }
```

Binary min-heap backed by `Array[T, A]`.

O(log n) `push`/`pop`, O(1) `peek` at the minimum element. Builds
from an existing array in O(n) via Floyd's heapify. Iteration yields
elements in storage order (NOT sorted order).

### Examples

```
var h = Heap[Int64]();
h.push(5);
h.push(1);
h.push(3);
h.peek();   // .Some(1)
h.pop();    // .Some(1)
h.pop();    // .Some(3)
```

### Representation

A single `Array[T, A]` field in standard binary-heap layout: the minimum
lives at index 0, children of node `i` are at `2i + 1` and `2i + 2`.

### Memory Model

Delegates storage to `Array[T, A]`, inheriting its COW value semantics.
Copying a `Heap` is O(1); the first mutation on a shared copy triggers
the array's copy-on-write barrier.

### Guarantees

- `peek()` always returns the minimum element.
- After `pop()`, the next-smallest element becomes the new minimum.
- Iteration order is unspecified (internal heap layout).

_Defined in `lang/std/collections/heap.ks`._

### Members

#### initializer `Empty`

```kestrel
public init() where A: Defaultable
```

Creates an empty min-heap with no allocation.

No heap memory is allocated until the first `push`. Use
`Heap(capacity:)` to pre-allocate when the expected size is known.

##### Examples

```
var h = Heap[Int64]();
h.isEmpty;  // true
```

_Defined in `lang/std/collections/heap.ks`._

#### initializer `From Data`

```kestrel
init(data: Array[T, A])
```

Internal constructor that wraps an existing array as the heap's
backing store. Used by `clone()` to avoid a redundant heapify.

_Defined in `lang/std/collections/heap.ks`._

#### initializer `From Iterable`

```kestrel
public init[I](from: I) where I: Iterable, I: not Static, I.Item == T, A: Defaultable
```

Builds a min-heap by collecting elements then heapifying in O(n).

All elements are first appended to the backing array, then
Floyd's algorithm establishes the heap invariant in a single
bottom-up pass. This is faster than pushing elements one at a
time (O(n) vs O(n log n)).

##### Examples

```
let h = Heap(from: [5, 3, 1, 4, 2]);
h.peek();   // .Some(1)
h.count;    // 5
```

_Defined in `lang/std/collections/heap.ks`._

#### initializer `With Allocator`

```kestrel
public init(allocator: A)
```

An empty heap whose storage will come from `allocator`.

_Defined in `lang/std/collections/heap.ks`._

#### initializer `With Capacity`

```kestrel
public init(capacity: Int64) where A: Defaultable
```

Creates an empty min-heap with at least `capacity` slots reserved.

Pre-allocates the backing array so that up to `capacity` elements
can be pushed without triggering a reallocation.

##### Examples

```
var h = Heap[Int64](capacity: 100);
h.count;  // 0
```

_Defined in `lang/std/collections/heap.ks`._

#### initializer `With Capacity And Allocator`

```kestrel
public init(capacity: Int64, allocator: A)
```

An empty heap with room for `capacity` elements, allocated from
`allocator`.

_Defined in `lang/std/collections/heap.ks`._

#### field `allocator`

```kestrel
public var allocator: A { get }
```

The allocator this heap's storage comes from.

_Defined in `lang/std/collections/heap.ks`._

#### function `clear`

```kestrel
public mutating func clear()
```

Removes all elements, retaining allocated capacity.

After calling `clear()`, `count` is 0 but the backing array keeps
its buffer so subsequent `push` calls avoid reallocation.

##### Examples

```
var h = Heap(from: [3, 1, 2]);
h.clear();
h.isEmpty;  // true
```

_Defined in `lang/std/collections/heap.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

Number of elements in the heap.

##### Examples

```
let h = Heap(from: [3, 1, 2]);
h.count;  // 3
```

_Defined in `lang/std/collections/heap.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

True when the heap contains no elements.

##### Examples

```
Heap[Int64]().isEmpty;  // true
Heap(from: [1]).isEmpty;  // false
```

_Defined in `lang/std/collections/heap.ks`._

#### function `peek`

```kestrel
public func peek() -> T?
```

Returns the minimum element without removing it. O(1).

Returns `.None` on an empty heap. The removing counterpart is
`pop()`.

##### Examples

```
let h = Heap(from: [3, 1, 2]);
h.peek();  // .Some(1)
Heap[Int64]().peek();  // .None
```

_Defined in `lang/std/collections/heap.ks`._

#### function `pop`

```kestrel
public mutating func pop() -> T?
```

Removes and returns the minimum element, or `.None` if empty. O(log n).

Swaps the root with the last element, removes the last, then sifts
the new root down to restore the heap invariant. The non-removing
mirror is `peek()`.

##### Examples

```
var h = Heap(from: [3, 1, 2]);
h.pop();  // .Some(1)
h.pop();  // .Some(2)
h.pop();  // .Some(3)
h.pop();  // .None
```

_Defined in `lang/std/collections/heap.ks`._

#### function `push`

```kestrel
public mutating func push(T)
```

Inserts `element`, maintaining the min-heap invariant. O(log n).

The element is appended to the backing array then sifted up to
restore the heap property. Amortized O(log n) because the array
may occasionally grow its buffer.

##### Examples

```
var h = Heap[Int64]();
h.push(3);
h.push(1);
h.peek();  // .Some(1)
```

_Defined in `lang/std/collections/heap.ks`._

#### function `reserveCapacity`

```kestrel
public mutating func reserveCapacity(Int64)
```

Ensures the backing array can hold at least `capacity` elements
without reallocating.

If the current capacity already meets or exceeds `minimumCapacity`, this
is a no-op. Otherwise the backing array grows to accommodate the
requested number of slots.

##### Examples

```
var h = Heap[Int64]();
h.reserveCapacity(100);
```

_Defined in `lang/std/collections/heap.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = T
```

`Iterable` element type.

_Defined in `lang/std/collections/heap.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = ArrayIterator[T, A]
```

`Iterable` iterator type — reuses the backing array's iterator.

_Defined in `lang/std/collections/heap.ks`._

#### function `iter`

```kestrel
public func iter() -> ArrayIterator[T, A]
```

Returns an iterator over elements in storage order (NOT sorted).

The iteration order reflects the internal heap layout, not the
sorted order. To consume elements smallest-first, use `pop()` in
a loop instead.

##### Examples

```
let h = Heap(from: [5, 3, 1]);
var iter = h.iter();
// yields elements in heap-array order, not 1, 3, 5
```

_Defined in `lang/std/collections/heap.ks`._

### Implements `Cloneable`

#### function `clone`

```kestrel
public func clone() -> Heap[T, A]
```

Returns a shallow copy of this heap. O(1).

The backing array's copy-on-write semantics mean the actual deep
copy is deferred until the first mutation on either the original
or the clone.

##### Examples

```
let h = Heap(from: [3, 1, 2]);
var h2 = h.clone();
h2.push(0);
h.peek();   // .Some(1) -- original unchanged
h2.peek();  // .Some(0)
```

_Defined in `lang/std/collections/heap.ks`._

## struct `KeysIterator`

```kestrel
public struct KeysIterator[K, V, A = GlobalAllocator] where K: Hashable, A: Allocator { /* private fields */ }
```

Single-pass iterator yielding only the keys of a dictionary.

Wraps a `DictionaryIterator[K, V, A]` and discards the value half of
each entry. Order matches the underlying entry iteration and is
unspecified.

### Examples

```
var it = ["a": 1, "b": 2].keys.iter();
it.next();  // Some("a")  — order unspecified
it.next();  // Some("b")
it.next();  // None
```

### Representation

Wraps a `DictionaryIterator[K, V, A]`.

### Memory Model

Value type. Aliases dictionary storage; do not retain across
mutations.

_Defined in `lang/std/collections/dictionary.ks`._

### Members

#### initializer `From Dict`

```kestrel
public init(dictIter: DictionaryIterator[K, V, A])
```

Wraps a `DictionaryIterator` to yield only its keys.

Prefer `KeysView.iter()` over calling this directly.

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = K
```

Element type yielded by `next()` — `K`.

_Defined in `lang/std/collections/dictionary.ks`._

#### function `next`

```kestrel
public mutating func next() -> K?
```

Returns the next key, or `None` when the underlying iterator
is exhausted.

##### Examples

```
var it = ["a": 1].keys.iter();
it.next();  // Some("a")
it.next();  // None
```

_Defined in `lang/std/collections/dictionary.ks`._

## struct `KeysView`

```kestrel
public struct KeysView[K, V, A = GlobalAllocator] where K: Hashable, A: Allocator { /* private fields */ }
```

Lazy `Iterable` view over the keys of a dictionary.

Returned by `Dictionary.keys`. Constructing the view is O(1) — it
stores the bucket pointer and capacity. The view is invalidated by
any mutation that may reallocate.

### Examples

```
let dict = ["a": 1, "b": 2];
for k in dict.keys { print(k) }
let arr = Array(from: dict.keys);
```

### Representation

A share of the source dictionary's storage.

### Memory Model

Holds a share of the storage (one refcount), so the view stays valid
after the dictionary changes or is dropped, and sees it unchanged.

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = K
```

`Iterable` element type — `K`.

_Defined in `lang/std/collections/dictionary.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = KeysIterator[K, V, A]
```

Concrete iterator type returned by `iter()`.

_Defined in `lang/std/collections/dictionary.ks`._

#### function `iter`

```kestrel
public func iter() -> KeysIterator[K, V, A]
```

Returns a fresh `KeysIterator[K, V, A]` over the view.

Each call returns a new iterator starting at the beginning of
the bucket array.

_Defined in `lang/std/collections/dictionary.ks`._

## struct `OrderedDictionary`

```kestrel
public struct OrderedDictionary[K, V, H = DefaultHasher] where K: Hashable, H: Hasher, H: Defaultable { /* private fields */ }
```

A hash map that remembers the order its keys were first inserted.

`OrderedDictionary` has the same O(1) average lookup as `Dictionary`,
but iteration, `keys`, `values` and formatting all follow insertion
order. Re-inserting an existing key replaces its value in place
without moving it. Use it wherever a round trip must keep the order
the author wrote: JSON objects, config files, form fields.

Entries can also be addressed by position with `entry(at:)` and
`index(of:)`.

### Examples

```
var d: OrderedDictionary[String, Int64] = ["zebra": 1, "apple": 2];
d.insert("mango", 3);
d.keys;            // ["zebra", "apple", "mango"]
d("apple");        // Some(2)
d.insert("zebra", 9);
d.keys;            // ["zebra", "apple", "mango"] — zebra keeps its slot
```

### Representation

Two fields: `entries`, an `Array[(K, V)]` holding the pairs in
order, and `positions`, a `Dictionary[K, Int64, H]` mapping each key
to its index in `entries`. `entries` is the single source of truth;
`positions` is derived from it and kept in sync by every mutation.

### Guarantees

- Lookup, `contains`, and inserting a new or existing key are O(1)
  on average.
- `remove` and `removeEntry(at:)` are O(n): later entries shift
  down one place and their positions are updated.
- `popLast` is O(1).
- Copies share storage until one side is mutated (both fields are
  copy-on-write).

_Defined in `lang/std/collections/ordered_dictionary.ks`._

### Members

#### initializer `Empty`

```kestrel
public init()
```

Creates an empty ordered dictionary with no allocation.

##### Examples

```
let d = OrderedDictionary[String, Int64]();
d.count;  // 0
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### initializer `From Pairs`

```kestrel
public init[I](from: I) where I: Iterable, I: not Static, I.Item == (K, V)
```

Creates an ordered dictionary from the `(key, value)` pairs an
iterable produces, in the order it produces them.

A repeated key keeps its first position and takes the last
value.

##### Examples

```
let d = OrderedDictionary(from: [("b", 1), ("a", 2), ("b", 3)]);
d.keys;    // ["b", "a"]
d("b");    // Some(3)
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### initializer `From Storage`

```kestrel
init(entries: Array[(K, V)], positions: Dictionary[K, Int64, H])
```

Wraps already-consistent fields. Internal.

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### subscript `Key`

```kestrel
public subscript(K) -> V? { get set }
```

The value stored under `key`, or `null` when absent.

Assigning `.Some(v)` inserts or replaces (a new key goes at the
end); assigning `.None` removes the key.

##### Examples

```
var d: OrderedDictionary[String, Int64] = ["a": 1];
d("a");          // Some(1)
d("z");          // null
d("b") = .Some(2);
d("a") = .None;
d.keys;          // ["b"]
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### subscript `Key With Default`

```kestrel
public subscript(K, default: V) -> V { get }
```

The value stored under `key`, or `defaultValue` when absent.

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["a": 1];
d("z", default: 0);  // 0
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### initializer `With Capacity`

```kestrel
public init(capacity: Int64)
```

Creates an empty ordered dictionary with room for at least
`capacity` entries before either backing store grows.

##### Examples

```
var d = OrderedDictionary[String, Int64](capacity: 64);
d.count;  // 0
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `clear`

```kestrel
public mutating func clear()
```

Removes every entry, keeping no allocation.

##### Examples

```
var d: OrderedDictionary[String, Int64] = ["a": 1];
d.clear();
d.isEmpty;  // true
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `contains`

```kestrel
public func contains(K) -> Bool
```

Returns `true` if `key` is present. O(1) average.

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["a": 1];
d.contains("a");  // true
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

The number of entries. O(1).

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["a": 1, "b": 2];
d.count;  // 2
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### field `entries`

```kestrel
var entries: Array[(K, V)]
```

The `(key, value)` pairs in insertion order. Internal rather than
private so the conditional extensions below can read it.

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `entry`

```kestrel
public func entry(at: Int64) -> (K, V)
```

Returns the entry at `index` in insertion order.

##### Errors

Panics when `index` is outside `0..<count`.

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
d.entry(at: 1);  // ("a", 2)
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### field `first`

```kestrel
public var first: (K, V)? { get }
```

The first-inserted entry, or `null` when empty.

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
d.first;  // Some(("b", 1))
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `index`

```kestrel
public func index(of: K) -> Int64?
```

Returns the position of `key` in insertion order, or `null` when
absent. O(1) average.

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
d.index(of: "a");  // Some(1)
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `insert`

```kestrel
public mutating func insert(K, V) -> V?
```

Inserts `value` under `key`, returning the value it replaced.

A new key is appended at the end; an existing key keeps its
position and only its value changes. O(1) average.

##### Examples

```
var d = OrderedDictionary[String, Int64]();
d.insert("a", 1);  // null
d.insert("a", 2);  // Some(1)
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

`true` when the dictionary has no entries. O(1).

##### Examples

```
OrderedDictionary[String, Int64]().isEmpty;  // true
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### field `keys`

```kestrel
public var keys: Array[K] { get }
```

The keys, in insertion order. Allocates a new array; O(n).

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
d.keys;  // ["b", "a"]
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### field `last`

```kestrel
public var last: (K, V)? { get }
```

The most recently inserted entry, or `null` when empty.

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
d.last;  // Some(("a", 2))
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `popLast`

```kestrel
public mutating func popLast() -> (K, V)?
```

Removes and returns the most recently inserted entry, or `null`
when empty. O(1).

##### Examples

```
var d: OrderedDictionary[String, Int64] = ["a": 1, "b": 2];
d.popLast();  // Some(("b", 2))
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### field `positions`

```kestrel
var positions: Dictionary[K, Int64, H]
```

Each key's index in `entries`. Derived from `entries`.

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `remove`

```kestrel
public mutating func remove(K) -> V?
```

Removes `key`, returning its value, or `null` when absent.

Later entries move up one place, so this is O(n).

##### Examples

```
var d: OrderedDictionary[String, Int64] = ["a": 1, "b": 2];
d.remove("a");  // Some(1)
d.keys;         // ["b"]
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `removeEntry`

```kestrel
public mutating func removeEntry(at: Int64) -> (K, V)
```

Removes and returns the entry at `index`. Later entries move up
one place; O(n).

##### Errors

Panics when `index` is outside `0..<count`.

##### Examples

```
var d: OrderedDictionary[String, Int64] = ["a": 1, "b": 2];
d.removeEntry(at: 0);  // ("a", 1)
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `retain`

```kestrel
public mutating func retain(where: (K, V) -> Bool)
```

Keeps only the entries for which `predicate` returns `true`,
preserving their relative order. O(n).

##### Examples

```
var d: OrderedDictionary[String, Int64] = ["a": 1, "b": 2, "c": 3];
d.retain(where: { (k, v) in v != 2 });
d.keys;  // ["a", "c"]
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `sort`

```kestrel
public mutating func sort(by: ((K, V), (K, V)) -> Bool)
```

Sorts the entries in place by key. Keys are unique, so the
result is fully determined. O(n log n).

##### Examples

```
var d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
d.sort(by: { (x, y) in x.0 < y.0 });
d.keys;  // ["a", "b"]
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `toDictionary`

```kestrel
public func toDictionary() -> Dictionary[K, V, H]
```

Converts to an unordered `Dictionary` with the same entries.

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["a": 1];
d.toDictionary();  // ["a": 1]
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### field `values`

```kestrel
public var values: Array[V] { get }
```

The values, in the insertion order of their keys. Allocates a
new array; O(n).

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
d.values;  // [1, 2]
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = (K, V)
```

`Iterable` element type — a `(key, value)` tuple.

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = ArrayIterator[(K, V)]
```

Iterator type returned by `iter()` — walks `entries` in order.

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### function `iter`

```kestrel
public func iter() -> ArrayIterator[(K, V)]
```

Iterates `(key, value)` pairs in insertion order.

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
for (k, v) in d { }  // ("b", 1), then ("a", 2)
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

### Implements `Cloneable`

#### function `clone`

```kestrel
public func clone() -> OrderedDictionary[K, V, H]
```

Returns a copy that shares storage until either side is mutated.

_Defined in `lang/std/collections/ordered_dictionary.ks`._

### Implements `Equatable`

_Conditional: `where K: Hashable, V: Equatable, H: Hasher, H: Defaultable`._

#### function `isEqual`

```kestrel
public func isEqual(to: OrderedDictionary[K, V, H]) -> Bool where K: Hashable, V: Equatable, H: Hasher, H: Defaultable
```

Returns `true` if both hold equal entries in the same order.

##### Examples

```
let a: OrderedDictionary[String, Int64] = ["a": 1, "b": 2];
let b: OrderedDictionary[String, Int64] = ["b": 2, "a": 1];
a == b;  // false — same entries, different order
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

### Implements `Formattable`

_Conditional: `where K: Hashable, K: Formattable, V: Formattable, H: Hasher, H: Defaultable`._

#### function `format`

```kestrel
public func format(into: mutating some Formatter, FormatOptions) where K: Hashable, K: Formattable, V: Formattable, H: Hasher, H: Defaultable
```

Writes `[k1: v1, k2: v2]` in insertion order; `[:]` when empty.

##### Examples

```
let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
"\(d)";  // "[b: 1, a: 2]"
```

_Defined in `lang/std/collections/ordered_dictionary.ks`._

### Implements `_ExpressibleByDictionaryLiteral`

_Conditional: `where K: Hashable, H: Hasher, H: Defaultable`._

#### typealias `Key`

```kestrel
type Key = K where K: Hashable, H: Hasher, H: Defaultable
```

Key type for the literal protocol — matches `K`.

_Defined in `lang/std/collections/ordered_dictionary.ks`._

#### typealias `Value`

```kestrel
type Value = V where K: Hashable, H: Hasher, H: Defaultable
```

Value type for the literal protocol — matches `V`.

_Defined in `lang/std/collections/ordered_dictionary.ks`._

### Implements `ExpressibleByDictionaryLiteral`

_Conditional: `where K: Hashable, H: Hasher, H: Defaultable`._

### Implements `Defaultable`

_Conditional: `where K: Hashable, H: Hasher, H: Defaultable`._

## struct `OrderedSet`

```kestrel
public struct OrderedSet[T, H = DefaultHasher] where T: Hashable, H: Hasher, H: Defaultable { /* private fields */ }
```

A hash set that remembers the order its elements were first inserted.

`OrderedSet` has the same O(1) average membership test as `Set`, but
iteration, `toArray()` and formatting follow insertion order.
Inserting an element that is already present leaves it where it is.
Elements can also be addressed by position with `element(at:)` and
`index(of:)`, which makes it a de-duplicating `Array` as much as an
ordered `Set`.

### Examples

```
var tags: OrderedSet[String] = ["b", "a"];
tags.insert("c");      // true
tags.insert("a");      // false — already present, stays second
tags.toArray();        // ["b", "a", "c"]
tags.index(of: "c");   // Some(2)
```

### Representation

An `OrderedDictionary[T, Unit, H]`, the same way `Set` wraps
`Dictionary`. All the ordering logic lives in `OrderedDictionary`.

### Guarantees

- `contains`, `index(of:)` and `insert` are O(1) on average.
- `remove` and `remove(at:)` are O(n): later elements shift down.
- `popLast` is O(1).
- Copies share storage until one side is mutated.

_Defined in `lang/std/collections/ordered_set.ks`._

### Members

#### typealias `Element`

```kestrel
type Element = T where T: Hashable, H: Hasher, H: Defaultable
```

`ExpressibleByArrayLiteral` element type — equals `T`.

_Defined in `lang/std/collections/ordered_set.ks`._

#### initializer `Empty`

```kestrel
public init()
```

Creates an empty ordered set with no allocation.

##### Examples

```
let s = OrderedSet[Int64]();
s.count;  // 0
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### initializer `From Elements`

```kestrel
public init[I](from: I) where I: Iterable, I: not Static, I.Item == T
```

Creates an ordered set from the elements an iterable produces,
keeping the first occurrence of each.

##### Examples

```
let s = OrderedSet(from: [3, 1, 3, 2]);
s.toArray();  // [3, 1, 2]
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### initializer `From Storage`

```kestrel
init(storage: OrderedDictionary[T, Unit, H])
```

Wraps an existing map. Internal.

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `clear`

```kestrel
public mutating func clear()
```

Removes every element.

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `contains`

```kestrel
public func contains(T) -> Bool
```

Returns `true` if `element` is in the set. O(1) average.

##### Examples

```
let s: OrderedSet[Int64] = [1, 2];
s.contains(2);  // true
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

The number of elements. O(1).

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `difference`

```kestrel
public func difference(OrderedSet[T, H]) -> OrderedSet[T, H]
```

Returns `self`'s elements that are not in `other`, in `self`'s
order.

##### Examples

```
let a: OrderedSet[Int64] = [3, 2, 1];
let b: OrderedSet[Int64] = [2];
a.difference(b).toArray();  // [3, 1]
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `element`

```kestrel
public func element(at: Int64) -> T
```

Returns the element at `index` in insertion order.

##### Errors

Panics when `index` is outside `0..<count`.

##### Examples

```
let s: OrderedSet[String] = ["b", "a"];
s.element(at: 0);  // "b"
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### field `first`

```kestrel
public var first: T? { get }
```

The first-inserted element, or `null` when empty.

##### Examples

```
let s: OrderedSet[Int64] = [3, 1];
s.first;  // Some(3)
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `index`

```kestrel
public func index(of: T) -> Int64?
```

Returns the position of `element` in insertion order, or `null`
when absent. O(1) average.

##### Examples

```
let s: OrderedSet[String] = ["b", "a"];
s.index(of: "a");  // Some(1)
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `insert`

```kestrel
public mutating func insert(T) -> Bool
```

Appends `element` if it is not already present, returning `true`
when it was added. An existing element keeps its position.
O(1) average.

##### Examples

```
var s = OrderedSet[Int64]();
s.insert(1);  // true
s.insert(1);  // false
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `intersection`

```kestrel
public func intersection(OrderedSet[T, H]) -> OrderedSet[T, H]
```

Returns `self`'s elements that are also in `other`, in `self`'s
order.

##### Examples

```
let a: OrderedSet[Int64] = [3, 2, 1];
let b: OrderedSet[Int64] = [1, 3];
a.intersection(b).toArray();  // [3, 1]
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

`true` when the set has no elements. O(1).

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `isSubset`

```kestrel
public func isSubset(of: OrderedSet[T, H]) -> Bool
```

Returns `true` if every element of `self` is in `other`, ignoring
order.

##### Examples

```
let a: OrderedSet[Int64] = [2, 1];
let b: OrderedSet[Int64] = [1, 2, 3];
a.isSubset(of: b);  // true
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### field `last`

```kestrel
public var last: T? { get }
```

The most recently inserted element, or `null` when empty.

##### Examples

```
let s: OrderedSet[Int64] = [3, 1];
s.last;  // Some(1)
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `popLast`

```kestrel
public mutating func popLast() -> T?
```

Removes and returns the most recently inserted element, or `null`
when empty. O(1).

##### Examples

```
var s: OrderedSet[Int64] = [5, 6];
s.popLast();  // Some(6)
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `remove`

```kestrel
public mutating func remove(T) -> T?
```

Removes `element`, returning it if it was present. Later elements
move up one place; O(n).

##### Examples

```
var s: OrderedSet[Int64] = [1, 2, 3];
s.remove(2);    // Some(2)
s.toArray();    // [1, 3]
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `remove`

```kestrel
public mutating func remove(at: Int64) -> T
```

Removes and returns the element at `index`. Later elements move
up one place; O(n).

##### Errors

Panics when `index` is outside `0..<count`.

##### Examples

```
var s: OrderedSet[Int64] = [5, 6];
s.remove(at: 0);  // 5
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `retain`

```kestrel
public mutating func retain(where: (T) -> Bool)
```

Keeps only the elements for which `predicate` returns `true`,
preserving their relative order. O(n).

##### Examples

```
var s: OrderedSet[Int64] = [4, 1, 2, 3];
s.retain(where: { it % 2 == 0 });
s.toArray();  // [4, 2]
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `sort`

```kestrel
public mutating func sort(by: (T, T) -> Bool)
```

Reorders the elements in place. O(n log n).

##### Examples

```
var s: OrderedSet[Int64] = [3, 1, 2];
s.sort(by: { (a, b) in a < b });
s.toArray();  // [1, 2, 3]
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### field `storage`

```kestrel
var storage: OrderedDictionary[T, Unit, H]
```

The backing map; values are the zero-size `Unit`.

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `toArray`

```kestrel
public func toArray() -> Array[T]
```

Returns the elements as an array in insertion order. O(n).

##### Examples

```
let s: OrderedSet[Int64] = [3, 1, 2];
s.toArray();  // [3, 1, 2]
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `toSet`

```kestrel
public func toSet() -> Set[T, H]
```

Converts to an unordered `Set` with the same elements.

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `union`

```kestrel
public func union(OrderedSet[T, H]) -> OrderedSet[T, H]
```

Returns `self`'s elements followed by `other`'s elements that
`self` lacks, each in its own order.

##### Examples

```
let a: OrderedSet[Int64] = [2, 1];
let b: OrderedSet[Int64] = [3, 1];
a.union(b).toArray();  // [2, 1, 3]
```

_Defined in `lang/std/collections/ordered_set.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = T
```

`Iterable` element type.

_Defined in `lang/std/collections/ordered_set.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = OrderedSetIterator[T]
```

Iterator type returned by `iter()`.

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `iter`

```kestrel
public func iter() -> OrderedSetIterator[T]
```

Iterates the elements in insertion order.

_Defined in `lang/std/collections/ordered_set.ks`._

### Implements `Cloneable`

#### function `clone`

```kestrel
public func clone() -> OrderedSet[T, H]
```

Returns a copy that shares storage until either side is mutated.

_Defined in `lang/std/collections/ordered_set.ks`._

### Implements `Equatable`

_Conditional: `where T: Hashable, H: Hasher, H: Defaultable`._

#### function `isEqual`

```kestrel
public func isEqual(to: OrderedSet[T, H]) -> Bool where T: Hashable, H: Hasher, H: Defaultable
```

Returns `true` if both hold equal elements in the same order.

##### Examples

```
let a: OrderedSet[Int64] = [1, 2];
let b: OrderedSet[Int64] = [2, 1];
a == b;  // false
```

_Defined in `lang/std/collections/ordered_set.ks`._

### Implements `Formattable`

_Conditional: `where T: Hashable, T: Formattable, H: Hasher, H: Defaultable`._

#### function `format`

```kestrel
public func format(into: mutating some Formatter, FormatOptions) where T: Hashable, T: Formattable, H: Hasher, H: Defaultable
```

Writes `{e1, e2, ...}` in insertion order; `{}` when empty.

##### Examples

```
let s: OrderedSet[Int64] = [3, 1, 2];
"\(s)";  // "{3, 1, 2}"
```

_Defined in `lang/std/collections/ordered_set.ks`._

### Implements `ExpressibleByArrayLiteral`

_Conditional: `where T: Hashable, H: Hasher, H: Defaultable`._

## struct `OrderedSetIterator`

```kestrel
public struct OrderedSetIterator[T] { /* private fields */ }
```

Iterator over an `OrderedSet`'s elements in insertion order.

Wraps the backing `OrderedDictionary`'s entry iterator and drops the
unit value.

_Defined in `lang/std/collections/ordered_set.ks`._

### Members

#### initializer `init`

```kestrel
init(inner: ArrayIterator[(T, Unit)])
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### field `inner`

```kestrel
var inner: ArrayIterator[(T, Unit)]
```

_Defined in `lang/std/collections/ordered_set.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = T
```

_Defined in `lang/std/collections/ordered_set.ks`._

#### function `next`

```kestrel
public mutating func next() -> T?
```

Returns the next element in insertion order, or `null` at the end.

_Defined in `lang/std/collections/ordered_set.ks`._

## enum `RangeBound`

```kestrel
public enum RangeBound
```

One end of a range: a position it includes, a position it stops
before, or no limit (Rust's `Bound`).

_Defined in `lang/std/collections/slice_methods.ks`._

### Members

#### case `Excluded`

```kestrel
case Excluded(Int64)
```

The range stops just before this position.

_Defined in `lang/std/collections/slice_methods.ks`._

#### case `Included`

```kestrel
case Included(Int64)
```

The range includes this position.

_Defined in `lang/std/collections/slice_methods.ks`._

#### case `Unbounded`

```kestrel
case Unbounded
```

The range runs to the collection's edge.

_Defined in `lang/std/collections/slice_methods.ks`._

## struct `ReversedSliceIterator`

```kestrel
public struct ReversedSliceIterator[T] { /* private fields */ }
```

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = T
```

_Defined in `lang/std/collections/views.ks`._

#### function `next`

```kestrel
public mutating func next() -> Optional[T]
```

_Defined in `lang/std/collections/views.ks`._

## struct `ReversedView`

```kestrel
public struct ReversedView[T] { /* private fields */ }
```

Multi-pass lazy view that iterates back-to-front without allocating.

_Defined in `lang/std/collections/views.ks`._

### Members

#### field `count`

```kestrel
public var count: Int64 { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `first`

```kestrel
public var first: Optional[T] { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `last`

```kestrel
public var last: Optional[T] { get }
```

_Defined in `lang/std/collections/views.ks`._

#### subscript `subscript`

```kestrel
public subscript(Int64) -> T { get }
```

Element `index` counted from the back. Panics when out of range.

_Defined in `lang/std/collections/views.ks`._

#### function `toOwned`

```kestrel
public func toOwned() -> Array[T]
```

Copies the elements, back to front, into an owned array.

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = T
```

_Defined in `lang/std/collections/views.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = ReversedSliceIterator[T]
```

_Defined in `lang/std/collections/views.ks`._

#### function `iter`

```kestrel
public func iter() -> ReversedSliceIterator[T]
```

_Defined in `lang/std/collections/views.ks`._

## protocol `SeqRange`

```kestrel
public protocol SeqRange
```

Any range-like `Int64` type: `Range`, `ClosedRange`, `RangeFrom`,
`RangeUpTo` and `RangeThrough`, through one generic parameter.

A conformer states its two ends; `resolve(count:)` turns them into a
half-open `Range[Int64]` against a collection's length. Text views read
the ends directly, so they can slice without counting first.

### Examples

```
(2..).resolve(5);    // 2..<5
(..=3).resolve(5);   // 0..<4
```

_Defined in `lang/std/collections/slice_methods.ks`._

### Members

#### field `endBound`

```kestrel
var endBound: RangeBound { get }
```

The upper end.

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `resolve`

```kestrel
public func resolve(Int64) -> Range[Int64]
```

The range as half-open `[start, end)` positions in a collection of
`count` elements. Unbounded ends become `0` and `count`.

_Defined in `lang/std/collections/slice_methods.ks`._

#### field `startBound`

```kestrel
var startBound: RangeBound { get }
```

The lower end.

_Defined in `lang/std/collections/slice_methods.ks`._

### Implements `SliceIndex`

#### typealias `SliceOutput`

```kestrel
type SliceOutput = Slice[T]
```

_Defined in `lang/std/collections/slice.ks`._

### Implements `ViewIndex`

_Conditional: `where V: TextView, V: not Static`._

#### typealias `Output`

```kestrel
type Output = V where V: TextView, V: not Static
```

_Defined in `lang/std/text/views.ks`._

### Implements `ViewWrappable`

_Conditional: `where V: TextView, V: not Static`._

#### typealias `WrappedOutput`

```kestrel
type WrappedOutput = V where V: TextView, V: not Static
```

_Defined in `lang/std/text/views.ks`._

## struct `Set`

```kestrel
public struct Set[T, H = DefaultHasher, A = GlobalAllocator] where T: Hashable, H: Hasher, H: Defaultable, A: Allocator { /* private fields */ }
```

An unordered hash set of unique elements, parameterized over the
hasher type `H` (defaults to `DefaultHasher`).

Backed by a `Dictionary[T, Unit, H, A]` — the dictionary's keys are
the set's elements, and `Unit` fills the value slot. Inherits
O(1) average-case lookup, insertion, and removal, plus
copy-on-write storage from the underlying dictionary: copying a
`Set` is O(1), with the deep clone deferred until either side
mutates. Iteration order is unspecified. For ordered or
associative-style storage, see `Array[T]` and `Dictionary[K, V]`.

### Examples

```
var fruits: Set = ["apple", "banana", "cherry"];
fruits.insert("date");
fruits.contains("apple");   // true
fruits.remove("banana");

let a: Set = [1, 2, 3];
let b: Set = [3, 4, 5];
a.union(b);                  // {1, 2, 3, 4, 5}
a.intersection(b);           // {3}
a.isSubset(of: b);           // false
```

### Set Literals

Sets share array-literal syntax — you tell the compiler which one
you want via the type annotation:

```
let empty: Set[Int64] = [];
let numbers: Set = [1, 2, 3];
let strings: Set[String] = ["a", "b", "c"];
```

### Hashing

Each element's hash is computed via `T: Hashable` and stored in the
underlying dictionary's bucket. The default, `DefaultHasher`, is
randomly keyed SipHash-1-3 (see `Dictionary`); write `Set[T, FastHasher]`
for the faster unkeyed hasher.

### Representation

One field, `dict: Dictionary[T, Unit, H, A]`. All set operations
delegate to the dictionary.

### Memory Model

Reference-counted storage with copy-on-write *value* semantics —
inherited from the backing `Dictionary`. Copying a `Set` is O(1)
and shares storage; the next mutation triggers the deep clone so
the change is invisible to other copies.

### Guarantees

- Elements are unique by `Hashable`/`Equatable` equality.
- Iteration order is **not** specified.
- Operations marked O(1) are amortized; the underlying dictionary
  resizes geometrically.

_Defined in `lang/std/collections/set.ks`._

### Members

#### typealias `Element`

```kestrel
type Element = T where T: Hashable, H: Hasher, H: Defaultable, A: Defaultable
```

`ExpressibleByArrayLiteral` element type — equals `T`.

_Defined in `lang/std/collections/set.ks`._

#### initializer `Empty`

```kestrel
public init() where A: Defaultable
```

Creates an empty set with no allocation.

The first insert allocates the smallest dictionary bucket
array (currently 8 slots). For pre-sized creation, use
`init(capacity:)`.

##### Examples

```
let set = Set[String]();
set.isEmpty;   // true
set.capacity;  // 0
```

_Defined in `lang/std/collections/set.ks`._

#### initializer `From Iterable`

```kestrel
public init[I](from: I) where I: Iterable, I: not Static, I.Item == T, A: Defaultable
```

Creates a set by inserting every element produced by an
iterable.

Duplicates collapse silently (insert returns `false` for the
already-present case). Capacity grows geometrically as
inserts arrive — for sized sources, follow up with
`shrinkToFit()` if memory matters.

##### Examples

```
let arr = [1, 2, 2, 3, 3, 3];
let set = Set(from: arr);    // {1, 2, 3}
let r   = Set(from: 1..<4);  // {1, 2, 3}
```

_Defined in `lang/std/collections/set.ks`._

#### initializer `With Allocator`

```kestrel
public init(allocator: A)
```

An empty set whose table will come from `allocator`. Nothing is
allocated until the first insert.

##### Examples

```
var arena = ArenaAllocator();
var s = Set[Int64, DefaultHasher, ArenaAllocator](allocator: arena);
s.insert(1);  // allocated from the arena
```

_Defined in `lang/std/collections/set.ks`._

#### initializer `With Capacity`

```kestrel
public init(capacity: Int64) where A: Defaultable
```

Creates an empty set sized to hold at least `capacity` elements
without resizing.

The actual allocated capacity rounds up to the next power of
two (minimum 8) per the underlying dictionary policy. A
non-positive `capacity` behaves like `init()`. Panics on
allocation failure.

##### Examples

```
var set = Set[String](capacity: 1000);
set.capacity;  // 1024
set.count;     // 0
```

_Defined in `lang/std/collections/set.ks`._

#### initializer `With Capacity And Allocator`

```kestrel
public init(capacity: Int64, allocator: A)
```

An empty set with room for at least `capacity` elements before
growing, allocated from `allocator`.

_Defined in `lang/std/collections/set.ks`._

#### function `all`

```kestrel
public func all(where: some (T) -> Bool) -> Bool
```

`true` when every element satisfies `predicate` (vacuously
true for empty sets).

Short-circuits on the first failure. Dual of
`any { ... }`.

##### Examples

```
Set([2, 4, 6]).all { (x) in x % 2 == 0 };  // true
Set([1, 2, 4]).all { (x) in x % 2 == 0 };  // false
Set[Int64]().all { (x) in false };           // true (vacuous)
```

_Defined in `lang/std/collections/set.ks`._

#### field `allocator`

```kestrel
public var allocator: A { get }
```

The allocator this set's table comes from.

_Defined in `lang/std/collections/set.ks`._

#### function `any`

```kestrel
public func any(where: some (T) -> Bool) -> Bool
```

`true` when at least one element satisfies `predicate`.

Alias for `contains { ... }` — both names exist so
predicate-style code reads naturally regardless of context.
Short-circuits.

##### Examples

```
Set([1, 2, 3]).any { (x) in x > 2 };  // true
Set[Int64]().any { (x) in true };     // false (empty)
```

_Defined in `lang/std/collections/set.ks`._

#### field `capacity`

```kestrel
public var capacity: Int64 { get }
```

Total bucket capacity in the backing dictionary — always
`>= count`.

Resizes (via the dictionary's 75% load policy) trigger the
next insert past the threshold. Use `reserveCapacity(...)` to
pre-grow and `shrinkToFit()` to release excess.

##### Examples

```
let set = Set[String](capacity: 100);
set.capacity;  // 128
```

_Defined in `lang/std/collections/set.ks`._

#### function `clear`

```kestrel
public mutating func clear()
```

Removes every element, leaving capacity untouched.

Forwards to the dictionary's `clear()`. Follow with
`shrinkToFit()` to release the buffer.

##### Examples

```
var set: Set = [1, 2, 3];
set.clear();      // set == {}
set.capacity;     // unchanged
```

_Defined in `lang/std/collections/set.ks`._

#### function `compactMap`

```kestrel
public func compactMap[U]((T) -> U?) -> Set[U, H] where U: Hashable
```

Returns a new set with each element run through `transform`,
dropping any `None` results.

Useful for parse-or-skip patterns. Same uniqueness caveat as
`map(...)` — collisions in the transformed values
collapse.

##### Examples

```
let set: Set = ["1", "two", "3"];
let nums = set.compactMap { (s) in Int64.parse(s) };
// {1, 3}  — "two" failed to parse
```

_Defined in `lang/std/collections/set.ks`._

#### function `contains`

```kestrel
public func contains(T) -> Bool
```

`true` if `element` is a member of the set; O(1) average.

Forwards to the dictionary's key lookup. For predicate-based
search use `contains { ... }`.

##### Examples

```
let set: Set = [1, 2, 3];
set.contains(2);  // true
set.contains(5);  // false
```

_Defined in `lang/std/collections/set.ks`._

#### function `contains`

```kestrel
public func contains(where: some (T) -> Bool) -> Bool
```

`true` if any element satisfies `predicate`.

Linear scan; short-circuits on the first match. `false` for
empty sets. The aliased shape `any { ... }` exists for
symmetry with `Array`.

##### Examples

```
Set([1, 2, 3]).contains { (x) in x > 2 };  // true
Set([1, 2, 3]).contains { (x) in x > 5 };  // false
```

_Defined in `lang/std/collections/set.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

Number of unique elements; O(1).

Forwards to the backing dictionary's `count`.

##### Examples

```
Set([1, 2, 3]).count;   // 3
Set[Int64]().count;     // 0
```

_Defined in `lang/std/collections/set.ks`._

#### function `countItems`

```kestrel
public func countItems(where: some (T) -> Bool) -> Int64
```

Returns the number of elements for which `predicate` is true.

Linear scan, no short-circuit. For just a presence check use
`any { ... }`; for a yes/no on every element,
`all { ... }`.

##### Examples

```
Set([1, 2, 3, 4, 5]).countItems { (x) in x % 2 == 0 };  // 2
Set[Int64]().countItems { (x) in true };                // 0
```

_Defined in `lang/std/collections/set.ks`._

#### function `deepClone`

```kestrel
public func deepClone() -> Set[T, H, A] where T: Hashable, T: Cloneable, H: Hasher, H: Defaultable
```

Returns a fully-detached copy of the set with no shared
storage; every element is also `clone()`-d.

Use over `clone()` when you specifically want to break the
lazy COW share — for example, before passing the copy to
another thread or system that might race with further
mutations.

##### Examples

```
let a: Set = [[1, 2], [3, 4]];  // Set of arrays
let b = a.deepClone();          // fully independent copy
```

_Defined in `lang/std/collections/set.ks`._

#### field `dict`

```kestrel
var dict: Dictionary[T, Unit, H, A]
```

Backing dictionary. Keys are the set's elements; values are
always `Unit()`.

_Defined in `lang/std/collections/set.ks`._

#### function `difference`

```kestrel
public func difference(Set[T, H, A]) -> Set[T, H, A]
```

Returns a new set of every element in `self` that is **not**
in `other` — the set difference, "self minus other".

Non-mutating mirror of `formDifference(...)`. Order of
arguments matters: `a.difference(b)` is generally not equal
to `b.difference(a)`.

##### Examples

```
let a: Set = [1, 2, 3];
let b: Set = [2, 3, 4];
a.difference(b);  // {1}
b.difference(a);  // {4}
```

_Defined in `lang/std/collections/set.ks`._

#### function `filter`

```kestrel
public func filter(where: some (T) -> Bool) -> Set[T, H, A]
```

Returns a new set containing only elements for which
`predicate` is true.

Non-mutating mirror of `retain { ... }`. Allocates a fresh
set; for in-place filtering use `retain` or
`removeAll { ... }`.

##### Examples

```
let set: Set = [1, 2, 3, 4, 5];
let evens = set.filter { (x) in x % 2 == 0 };  // {2, 4}
```

_Defined in `lang/std/collections/set.ks`._

#### function `find`

```kestrel
public func find(where: some (T) -> Bool) -> Optional[&T]
```

Lends *some* element matching `predicate`, or `None`.

"First" is determined by iteration order, which is
unspecified — treat the result as arbitrary among matching
elements. Short-circuits on the first match.

##### Examples

```
let set: Set = [1, 2, 3, 4, 5];
set.find { (x) in x > 3 };   // Some(4) or Some(5)
set.find { (x) in x > 99 };  // None
```

_Defined in `lang/std/collections/set.ks`._

#### function `flatMap`

```kestrel
public func flatMap[U]((T) -> Set[U, H]) -> Set[U, H] where U: Hashable
```

Returns a new set formed by unioning every set produced by
`transform`.

Each element maps to a `Set[U, H]`; those sets are merged
together. The result holds the unique union — duplicates
across sub-sets collapse, as with all set operations.

##### Examples

```
let set: Set = [1, 2];
let expanded = set.flatMap { (x) in Set([x, x * 10]) };
// {1, 10, 2, 20}
```

_Defined in `lang/std/collections/set.ks`._

#### function `formDifference`

```kestrel
public mutating func formDifference(Set[T, H, A])
```

In-place difference: removes every element of `self` that **is**
in `other`.

Mutating mirror of `difference(...)`. The result is "self
minus other".

##### Examples

```
var a: Set = [1, 2, 3];
let b: Set = [2, 3, 4];
a.formDifference(b);  // a == {1}
```

_Defined in `lang/std/collections/set.ks`._

#### function `formIntersection`

```kestrel
public mutating func formIntersection(Set[T, H, A])
```

In-place intersection: removes every element of `self` that
is **not** in `other`.

Mutating mirror of `intersection(...)`. Iterates over
`self`, so the cost scales with `self.count`, not
`other.count`.

##### Examples

```
var a: Set = [1, 2, 3];
let b: Set = [2, 3, 4];
a.formIntersection(b);  // a == {2, 3}
```

_Defined in `lang/std/collections/set.ks`._

#### function `formSymmetricDifference`

```kestrel
public mutating func formSymmetricDifference(Set[T, H, A])
```

In-place symmetric difference: keeps elements in exactly one
of `self` or `other`.

Mutating mirror of `symmetricDifference(...)`. Two passes:
removes shared elements, then inserts elements unique to
`other`.

##### Examples

```
var a: Set = [1, 2, 3];
let b: Set = [2, 3, 4];
a.formSymmetricDifference(b);  // a == {1, 4}
```

_Defined in `lang/std/collections/set.ks`._

#### function `formUnion`

```kestrel
public mutating func formUnion(Set[T, H, A])
```

In-place union: adds every element of `other` to `self`.

Mutating mirror of `union(...)`. For multi-source unions,
chain calls or use `insert(contentsOf:)` over the elements.

##### Examples

```
var a: Set = [1, 2];
let b: Set = [2, 3];
a.formUnion(b);  // a == {1, 2, 3}
```

_Defined in `lang/std/collections/set.ks`._

#### function `getDict`

```kestrel
func getDict() -> Dictionary[T, Unit, H, A]
```

Returns the backing `Dictionary[T, Unit, H, A]`. Internal helper
for extensions that need direct dictionary access.

_Defined in `lang/std/collections/set.ks`._

#### function `insert`

```kestrel
public mutating func insert(T) -> Bool
```

Inserts `element`, returning whether it was newly added.

Returns `true` if the element was added, `false` if it was
already present (in which case the set is unchanged). May
trigger a dictionary resize and COW. For bulk inserts, see
`insert(contentsOf:)`.

##### Examples

```
var set: Set = [1, 2];
set.insert(3);  // true; set == {1, 2, 3}
set.insert(2);  // false; already present
```

_Defined in `lang/std/collections/set.ks`._

#### function `insert`

```kestrel
public mutating func insert[I](contentsOf: I) where I: Iterable, I: not Static, I.Item == T
```

Inserts every element produced by an iterable; duplicates
collapse silently.

Sugar for "insert in a loop". For union with another `Set`,
prefer `formUnion(...)` — it's the same semantically but
reads more naturally.

##### Examples

```
var set: Set = [1, 2];
set.insert(contentsOf: [3, 4, 5]);  // {1, 2, 3, 4, 5}
set.insert(contentsOf: 5..<8);      // {1, 2, 3, 4, 5, 6, 7}
```

_Defined in `lang/std/collections/set.ks`._

#### function `intersection`

```kestrel
public func intersection(Set[T, H, A]) -> Set[T, H, A]
```

Returns a new set containing only elements present in both
`self` and `other`.

Non-mutating mirror of `formIntersection(...)`. For
efficiency, iterates over `self`; pass the smaller set as the
receiver if it matters.

##### Examples

```
let a: Set = [1, 2, 3];
let b: Set = [2, 3, 4];
a.intersection(b);  // {2, 3}
```

_Defined in `lang/std/collections/set.ks`._

#### function `isDisjoint`

```kestrel
public func isDisjoint(with: Set[T, H, A]) -> Bool
```

`true` if `self` and `other` share no elements.

Iterates over the smaller set for efficiency (swaps the
arguments internally if needed). Empty sets are disjoint
from anything, including each other.

##### Examples

```
let a: Set = [1, 2];
let b: Set = [3, 4];
let c: Set = [2, 3];
a.isDisjoint(with: b);  // true
a.isDisjoint(with: c);  // false (share 2)
```

_Defined in `lang/std/collections/set.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

`true` when the set has no elements; equivalent to
`count == 0`.

##### Examples

```
Set[Int64]().isEmpty;   // true
Set([1]).isEmpty;       // false
```

_Defined in `lang/std/collections/set.ks`._

#### function `isStrictSubset`

```kestrel
public func isStrictSubset(of: Set[T, H, A]) -> Bool
```

`true` if `self` is a subset of `other` and the two sets are
not equal.

Strict (proper) subset — excludes the case where the sets are
equal. Mirror of `isStrictSuperset(of:)`.

##### Examples

```
let a: Set = [1, 2];
let b: Set = [1, 2, 3];
a.isStrictSubset(of: b);  // true
a.isStrictSubset(of: a);  // false (equal, not strict)
```

_Defined in `lang/std/collections/set.ks`._

#### function `isStrictSuperset`

```kestrel
public func isStrictSuperset(of: Set[T, H, A]) -> Bool
```

`true` if `self` is a superset of `other` and the two sets
are not equal.

Strict (proper) superset. Mirror of `isStrictSubset(of:)`.

##### Examples

```
let a: Set = [1, 2, 3];
let b: Set = [1, 2];
a.isStrictSuperset(of: b);  // true
a.isStrictSuperset(of: a);  // false (equal, not strict)
```

_Defined in `lang/std/collections/set.ks`._

#### function `isSubset`

```kestrel
public func isSubset(of: Set[T, H, A]) -> Bool
```

`true` if every element of `self` appears in `other`.

A set is always a subset of itself (reflexive). Short-circuits
on the first missing element, and skips the inner scan when
`self.count > other.count`. For "subset but not equal" use
`isStrictSubset(of:)`.

##### Examples

```
let a: Set = [1, 2];
let b: Set = [1, 2, 3];
a.isSubset(of: b);  // true
b.isSubset(of: a);  // false
a.isSubset(of: a);  // true
```

_Defined in `lang/std/collections/set.ks`._

#### function `isSuperset`

```kestrel
public func isSuperset(of: Set[T, H, A]) -> Bool
```

`true` if every element of `other` appears in `self`.

Reflexive (a set is its own superset). Implemented as
`other.isSubset(of: self)` for code reuse.

##### Examples

```
let a: Set = [1, 2, 3];
let b: Set = [1, 2];
a.isSuperset(of: b);  // true
b.isSuperset(of: a);  // false
```

_Defined in `lang/std/collections/set.ks`._

#### function `map`

```kestrel
public func map[U]((T) -> U) -> Set[U, H] where U: Hashable
```

Returns a new set with each element run through `transform`.

**Cardinality may shrink**: if `transform` maps two distinct
elements to the same output, the result holds only one copy
(sets are unique). For an `Optional`-aware variant that drops
`None`, use `compactMap(...)`.

##### Examples

```
let set: Set = [1, 2, 3];
let doubled = set.map { (x) in x * 2 };
// {2, 4, 6}

let words: Set = ["Hello", "WORLD"];
let lower = words.map { (s) in s.lowercase() };
// {"hello", "world"} — even though both originals lowercase to distinct strings
```

_Defined in `lang/std/collections/set.ks`._

#### function `max`

```kestrel
public func max() -> Optional[&T] where T: Hashable, T: Comparable, H: Hasher, H: Defaultable
```

Lends the largest element, or `None` for an empty set.

Single linear pass. Mirror of `min()`.

##### Examples

```
Set([3, 1, 4]).max();  // Some(4)
Set[Int64]().max();    // None
```

_Defined in `lang/std/collections/set.ks`._

#### function `min`

```kestrel
public func min() -> Optional[&T] where T: Hashable, T: Comparable, H: Hasher, H: Defaultable
```

Lends the smallest element, or `None` for an empty set.

Single linear pass; ties go to the first occurrence in
iteration order (which is unspecified, so equally-minimal
elements compare equal anyway).

##### Examples

```
Set([3, 1, 4]).min();  // Some(1)
Set[Int64]().min();    // None
```

_Defined in `lang/std/collections/set.ks`._

#### function `remove`

```kestrel
public mutating func remove(T) -> T?
```

Removes `element` if present and returns the *stored* element,
or `None` if it was absent.

Returning the stored value (rather than a `Bool`) matters when
equality is coarser than identity — e.g. case-insensitive keys —
because the set's copy may differ from the probe you passed in.
Leaves a tombstone in the backing dictionary — see
`Dictionary.remove`. Tombstones are reclaimed by the next
resize. Triggers COW only when an element is actually removed.

##### Examples

```
var set: Set = [1, 2, 3];
set.remove(2);  // .Some(2); set == {1, 3}
set.remove(5);  // .None;    set unchanged
```

_Defined in `lang/std/collections/set.ks`._

#### function `removeAll`

```kestrel
public mutating func removeAll(where: some (T) -> Bool)
```

Removes every element for which `predicate` is true.

Inverse of `retain { ... }`. Same two-pass structure.

##### Examples

```
var set: Set = [1, 2, 3, 4, 5];
set.removeAll { (x) in x % 2 == 0 };  // {1, 3, 5}
```

_Defined in `lang/std/collections/set.ks`._

#### function `reserveCapacity`

```kestrel
public mutating func reserveCapacity(Int64)
```

Grows the backing dictionary so at least `minimumCapacity`
elements fit without resizing.

No-op when current capacity already suffices. Implemented by
rebuilding the underlying dictionary at the new capacity (a
little heavier than `Dictionary.reserveCapacity` directly,
since it reinserts each element). Opposite of `shrinkToFit()`.

##### Examples

```
var set = Set[String]();
set.reserveCapacity(1000);
// No reallocations for the first ~750 inserts.
```

_Defined in `lang/std/collections/set.ks`._

#### function `retain`

```kestrel
public mutating func retain(where: some (T) -> Bool)
```

Keeps only elements for which `predicate` is true.

Two-pass implementation: collects elements to remove, then
deletes each. Stable in iteration semantics (set is unordered
anyway). Mirror is `removeAll { ... }`.

##### Examples

```
var set: Set = [1, 2, 3, 4, 5];
set.retain { (x) in x % 2 == 0 };  // {2, 4}
```

_Defined in `lang/std/collections/set.ks`._

#### function `shrinkToFit`

```kestrel
public mutating func shrinkToFit()
```

Reduces backing-dictionary capacity to fit the current count.

Rebuilds the dictionary at a smaller capacity, dropping any
tombstones. No-op when capacity already matches. Useful after
large removals.

##### Examples

```
var set = Set[String](capacity: 1000);
set.insert("a");
set.shrinkToFit();  // capacity drops toward count
```

_Defined in `lang/std/collections/set.ks`._

#### function `sorted`

```kestrel
public func sorted() -> Array[T] where T: Hashable, T: Comparable, H: Hasher, H: Defaultable
```

Returns the set's elements as an ascending-sorted `Array[T]`.

Convenience for "I want this set as an ordered list". Duplicates
have already collapsed in the set, so the result has no repeats.

##### Examples

```
Set([3, 1, 4, 1, 5]).sorted();  // [1, 3, 4, 5]
```

_Defined in `lang/std/collections/set.ks`._

#### function `sum`

```kestrel
public func sum() -> T where T: Hashable, T: Addable, T.Output == T, T: Defaultable, H: Hasher, H: Defaultable
```

Returns the sum of every element, starting from `T()` (the
default-constructed zero).

Empty sets return `T()` — `0` for `Int64`, `""` for `String`,
etc. Linear in `count`.

##### Examples

```
Set([1, 2, 3]).sum();  // 6
Set[Int64]().sum();    // 0
```

_Defined in `lang/std/collections/set.ks`._

#### function `symmetricDifference`

```kestrel
public func symmetricDifference(Set[T, H, A]) -> Set[T, H, A]
```

Returns a new set of elements in exactly one of `self` or
`other`.

Non-mutating mirror of `formSymmetricDifference(...)`.
Equivalent to `union(...) - intersection(...)`. The
operation is commutative — order of arguments doesn't change
the result.

##### Examples

```
let a: Set = [1, 2, 3];
let b: Set = [2, 3, 4];
a.symmetricDifference(b);  // {1, 4}
```

_Defined in `lang/std/collections/set.ks`._

#### function `toArray`

```kestrel
public func toArray() -> Array[T]
```

Returns an `Array[T]` with every element of the set.

Order matches iteration order (i.e. unspecified). Capacity is
pre-reserved to `count` so the build avoids reallocations.
For an ordering, follow with `Array.sort()` or
`sorted()` (in the `T: Comparable` extension below).

##### Examples

```
let set: Set = [1, 2, 3];
let arr = set.toArray();  // [1, 2, 3] in some order
```

_Defined in `lang/std/collections/set.ks`._

#### function `union`

```kestrel
public func union(Set[T, H, A]) -> Set[T, H, A]
```

Returns a new set containing every element from `self` and
`other`.

Non-mutating mirror of `formUnion(...)`. Internally clones
`self` (cheap COW) and adds `other` into the copy.

##### Examples

```
let a: Set = [1, 2, 3];
let b: Set = [3, 4, 5];
a.union(b);  // {1, 2, 3, 4, 5}
```

_Defined in `lang/std/collections/set.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = T
```

`Iterable` element type — `T`.

_Defined in `lang/std/collections/set.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = SetIterator[T, H, A]
```

Concrete iterator type returned by `iter()`.

_Defined in `lang/std/collections/set.ks`._

#### function `iter`

```kestrel
public func iter() -> SetIterator[T, H, A]
```

Returns a single-pass `SetIterator[T, H, A]` over the elements.

Order is unspecified and may change between mutations. The
iterator borrows the underlying buffer; do not mutate the
set while iterating.

##### Examples

```
for item in set.iter() { print(item); }
let arr = Array(from: set);
```

_Defined in `lang/std/collections/set.ks`._

### Implements `Cloneable`

#### function `clone`

```kestrel
public func clone() -> Set[T, H, A]
```

Returns a `Set` sharing the same storage; the deep copy is
deferred until either side mutates.

O(1) — bumps the backing dictionary's `RcBox` refcount. The
first mutation on either side triggers the deep clone. For
an immediate eager copy, use `deepClone()` (in the
`T: Cloneable` extension below).

##### Examples

```
let a: Set = [1, 2, 3];
var b = a.clone();   // O(1), shares storage
b.insert(4);         // b deep-copies here; a is unchanged
```

_Defined in `lang/std/collections/set.ks`._

### Implements `Equatable`

_Conditional: `where T: Hashable, H: Hasher, H: Defaultable`._

#### function `isEqual`

```kestrel
public func isEqual(to: Set[T, H, A]) -> Bool where T: Hashable, H: Hasher, H: Defaultable
```

`true` when `self` and `other` contain exactly the same
elements.

Order-independent (sets are unordered). Implemented as
"equal counts and `self.isSubset(of: other)`" — short-circuits
at the count check.

##### Examples

```
Set([1, 2, 3]).isEqual(to: Set([3, 2, 1]));  // true
Set([1, 2]).isEqual(to: Set([1, 2, 3]));     // false
```

_Defined in `lang/std/collections/set.ks`._

### Implements `Hashable`

_Conditional: `where T: Hashable, H: Hasher, H: Defaultable`._

#### function `hash`

```kestrel
public func hash[H2](into: mutating H2) where H2: Hasher, T: Hashable, H: Hasher, H: Defaultable
```

Order-independent hash: hashes each element with a fresh hasher
and combines the per-element digests with a commutative
(wrapping) sum, then feeds the count and combined sum into
`hasher`.

Consistent with `Equatable`: equal sets (same elements, any
insertion order) produce equal hashes.

##### Examples

```
var h = DefaultHasher();
let s: Set = [1, 2, 3];
s.hash(into: h);   // same digest as for a set built as [3, 2, 1]
```

_Defined in `lang/std/collections/set.ks`._

### Implements `Formattable`

_Conditional: `where T: Formattable, T: Hashable, H: Hasher, H: Defaultable`._

#### function `format`

```kestrel
public func format(into: mutating some Formatter, FormatOptions) where T: Formattable, T: Hashable, H: Hasher, H: Defaultable
```

Renders the set as `"{" + elements.joined(by: ", ") + "}"`,
passing `options` to each element's `format`.

##### Examples

```
Set([1, 2, 3]).format();  // "{1, 2, 3}" — order unspecified
Set[Int64]().format();    // "{}"
"\(Set([1, 2, 3]))";      // "{1, 2, 3}" via interpolation
```

_Defined in `lang/std/collections/set.ks`._

### Implements `ExpressibleByArrayLiteral`

_Conditional: `where T: Hashable, H: Hasher, H: Defaultable, A: Defaultable`._

## struct `SetIterator`

```kestrel
public struct SetIterator[T, H = DefaultHasher, A = GlobalAllocator] where T: Hashable, H: Hasher, H: Defaultable, A: Allocator { /* private fields */ }
```

Single-pass forward iterator over the elements of a `Set[T, H, A]`.

Returned by `Set.iter()`. Wraps the underlying
`DictionaryIterator[T, Unit, A]` and discards the (unused) value
half of each entry, yielding only the key. Iteration order
matches the underlying bucket layout and is unspecified.

### Examples

```
let set: Set = [1, 2, 3];
for item in set { print(item); }
```

### Representation

Wraps a `DictionaryIterator[T, Unit, A]`.

### Memory Model

Value type. Aliases the source set's bucket array; do not retain
across mutations of the set.

_Defined in `lang/std/collections/set.ks`._

### Members

#### initializer `From Dict`

```kestrel
public init(dictIter: DictionaryIterator[T, Unit, A])
```

Wraps a `DictionaryIterator` to yield only its keys.

Low-level — prefer `Set.iter()` over calling this directly.

_Defined in `lang/std/collections/set.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = T
```

Element type yielded by `next()` — `T`.

_Defined in `lang/std/collections/set.ks`._

#### function `next`

```kestrel
public mutating func next() -> T?
```

Returns the next element, or `None` when the underlying
iterator is exhausted.

Once exhausted, the iterator stays exhausted.

##### Examples

```
var it = Set([1, 2]).iter();
it.next();  // Some(1)  — order unspecified
it.next();  // Some(2)
it.next();  // None
```

_Defined in `lang/std/collections/set.ks`._

## struct `Slice`

```kestrel
public struct Slice[T]: not Copyable { /* private fields */ }
```

A run of `T`s laid out back to back, viewed in place.

`Slice[T]` is unsized: you only ever hold one behind a reference,
`&Slice[T]` or `&mutating Slice[T]`, which is two words (the first
element's address and the count). `xs(1..<3)` on an `Array` or on
another slice lends one; nothing is copied.

A slice doesn't own its elements and doesn't keep the buffer alive. A
slice of an `Array` is only valid until the array next reallocates
(`append`, `reserveCapacity`, …) or is dropped; using it after that
reads freed memory. The compiler does not check this.

### Examples

```
var xs = [1, 2, 3, 4, 5];
let mid = &xs(1..<4);   // [2, 3, 4]
mid(0);                 // 2
mid(1..<3);             // [3, 4], a slice of the same elements
xs(1..<4)(0) = 20;      // xs == [1, 20, 3, 4, 5]
```

_Defined in `lang/std/collections/slice.ks`._

### Members

#### function `all`

```kestrel
public func all(where: some (T) -> Bool) -> Bool where T: Copyable
```

`true` when every element satisfies `predicate`. O(n).

Short-circuits on the first failure. Vacuously true for empty
collections.

##### Examples

```
[2, 4, 6].all(where: { it % 2 == 0 });  // true
[2, 3, 6].all(where: { it % 2 == 0 });  // false
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `any`

```kestrel
public func any(where: some (T) -> Bool) -> Bool where T: Copyable
```

`true` when at least one element satisfies `predicate`. O(n).

Short-circuits on the first match. Always `false` for empty
collections.

##### Examples

```
[1, 2, 3].any(where: { it > 2 });  // true
[1, 2, 3].any(where: { it > 5 });  // false
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `asPointer`

```kestrel
public func asPointer() -> Pointer[T] where T: Copyable
```

Pointer to the first element. The pointer aliases the collection's
buffer; do not outlive the source or mutate through it.

##### Safety

Reading past `count` is undefined behavior.

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `asSlice`

```kestrel
public func asSlice() -> &Slice[T]
```

Itself: a slice is already the in-place view.

_Defined in `lang/std/collections/slice.ks`._

#### function `asUnsafeSlice`

```kestrel
public func asUnsafeSlice() -> UnsafeSlice[T] where T: Copyable
```

The elements as a raw `(pointer, count)` view, for algorithms that
walk the buffer directly. Only valid until the owner next changes,
so never hand it out.

_Defined in `lang/std/collections/slice.ks`._

#### function `assign`

```kestrel
public mutating func assign(from: &Slice[T]) where T: Copyable
```

Overwrites every element with the matching element of `other`.
Panics if the counts differ.

_Defined in `lang/std/collections/slice.ks`._

#### function `binarySearch`

```kestrel
public func binarySearch(T) -> Int64? where T: Comparable, T: Copyable
```

Binary search for `element`. Returns its index or `None`. O(log n).

When duplicates exist, which index is returned is unspecified.

##### Safety

The collection must be sorted in ascending order. Calling on
unsorted data won't crash but may produce false negatives.

##### Examples

```
[1, 2, 3, 4, 5].binarySearch(3);  // Some(2)
[1, 2, 3, 4, 5].binarySearch(6);  // None
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `chunks`

```kestrel
public func chunks(of: Int64) -> ChunksView[T] where T: Copyable
```

Multi-pass lazy view over non-overlapping `size`-sized chunks. The
last chunk is shorter when `count` isn't a multiple of `size`.
Panics if `size <= 0`.

```
let v = [1, 2, 3, 4, 5].chunks(of: 2);
v.count;          // 3
v(2).count;       // 1
```

_Defined in `lang/std/collections/views.ks`._

#### function `compactMap`

```kestrel
public func compactMap[U]((T) -> Optional[U]) -> Array[U] where T: Copyable
```

Maps every element through `transform`, dropping `.None` results.
O(n).

##### Examples

```
["1", "x", "3"].compactMap { Int64.parse(it) };  // [1, 3]
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `contains`

```kestrel
public func contains(T) -> Bool where T: Equatable, T: Copyable
```

`true` if the collection contains `element`. O(n).

Linear scan; short-circuits on the first match.

##### Examples

```
[1, 2, 3].contains(2);  // true
[1, 2, 3].contains(5);  // false
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

Element count.

_Defined in `lang/std/collections/slice.ks`._

#### function `countItems`

```kestrel
public func countItems(where: some (T) -> Bool) -> Int64 where T: Copyable
```

Number of elements for which `predicate` is true. O(n).

##### Examples

```
[1, 2, 3, 4, 5].countItems(where: { it % 2 == 0 });  // 2
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `drop`

```kestrel
public func drop(first: Int64) -> &Slice[T]
```

Everything after the first `count` elements.

_Defined in `lang/std/collections/slice.ks`._

#### function `drop`

```kestrel
public func drop(last: Int64) -> &Slice[T]
```

Everything before the last `count` elements.

_Defined in `lang/std/collections/slice.ks`._

#### function `ends`

```kestrel
public func ends(with: &Slice[T]) -> Bool where T: Equatable, T: Copyable
```

`true` if the trailing elements match `suffix`. O(k) where k is
the suffix length. Accepts anything that lends a `Slice[T]`.

##### Examples

```
[1, 2, 3].ends(with: [2, 3]);  // true
[1, 2, 3].ends(with: [1, 2]);  // false
[1, 2, 3].ends(with: []);       // true (vacuous)
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `fill`

```kestrel
public mutating func fill(with: T) where T: Copyable
```

Sets every element of the slice to `value`.

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `filter`

```kestrel
public func filter(where: some (T) -> Bool) -> Array[T] where T: Copyable
```

Returns a new array containing every element matching `predicate`.
O(n). Result size is unknown; uses geometric growth.

##### Examples

```
[1, 2, 3, 4].filter(where: { it % 2 == 0 });  // [2, 4]
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `find`

```kestrel
public func find(where: some (T) -> Bool) -> Optional[&T] where T: Copyable
```

Lends the first element matching `predicate`, or `None`. O(n).

##### Examples

```
[1, 2, 3, 4, 5].find(where: { it > 3 });  // Some(4)
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `findLast`

```kestrel
public func findLast(where: some (T) -> Bool) -> Optional[&T] where T: Copyable
```

Lends the last element matching `predicate`, or `None`. O(n).

##### Examples

```
[1, 2, 3, 2, 1].findLast(where: { it > 1 });  // Some(2)
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### field `first`

```kestrel
public var first: Optional[&T] where T: Copyable { get }
```

Lends the first element in place, or `.None` for an empty collection.
O(1). A binding (`let f = xs.first`) copies it out.

Read-only — to remove the first element from an `Array`, use
`popFirst()`.

##### Examples

```
[1, 2, 3].first;  // Some(1)
[].first;          // None
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `firstIndex`

```kestrel
public func firstIndex(where: some (T) -> Bool) -> Int64? where T: Copyable
```

Index of the first element matching `predicate`, or `None`. O(n).

Short-circuits on the first match. For value-based search on
`Equatable` collections, use `firstIndex(of:)`.

##### Examples

```
[1, 2, 3, 4, 5].firstIndex(where: { it > 3 });   // Some(3)
[1, 2, 3].firstIndex(where: { it > 10 });         // None
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `firstIndex`

```kestrel
public func firstIndex(of: T) -> Int64? where T: Equatable, T: Copyable
```

Index of the first element equal to `element`, or `None`. O(n).

##### Examples

```
[1, 2, 3, 2].firstIndex(of: 2);  // Some(1)
[1, 2, 3].firstIndex(of: 5);      // None
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `flatMap`

```kestrel
public func flatMap[U]((T) -> Array[U]) -> Array[U] where T: Copyable
```

Maps every element through `transform` and concatenates the results
into one flat array. O(n + total_output).

##### Examples

```
[1, 2, 3].flatMap { [it, it * 10] };  // [1, 10, 2, 20, 3, 30]
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### field `indices`

```kestrel
public var indices: Range[Int64] where T: Copyable { get }
```

Half-open range `0..<count`.

##### Examples

```
[10, 20, 30].indices;  // 0..<3
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

`true` when `count == 0`.

_Defined in `lang/std/collections/slice.ks`._

#### function `isSorted`

```kestrel
public func isSorted() -> Bool where T: Comparable, T: Copyable
```

`true` if elements are in non-decreasing order. O(n).

Equal adjacent elements are allowed. Empty and single-element
collections are vacuously sorted.

##### Examples

```
[1, 2, 3].isSorted();  // true
[1, 3, 2].isSorted();  // false
[1, 1, 1].isSorted();  // true
[].isSorted();          // true
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `isValid`

```kestrel
public func isValid(index: Int64) -> Bool where T: Copyable
```

`true` if `index` is in `[0, count)`.

##### Examples

```
[10, 20, 30].isValid(index: 2);   // true
[10, 20, 30].isValid(index: 3);   // false
[10, 20, 30].isValid(index: -1);  // false
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `joined`

```kestrel
public func joined(by: String) -> String where T: Formattable, T: Copyable
```

Concatenates each element's string representation, separated by
`separator`.

Each element is rendered with its `format()` method using default
`FormatOptions`. The default `separator` is empty (raw
concatenation). An empty collection produces `""`. Works on arrays
and on slices of them alike. For the bracketed debug form
(`"[1, 2, 3]"`), use `format()` directly.

##### Examples

```
[1, 2, 3].joined(by: ", ");          // "1, 2, 3"
[1, 2, 3].joined();                   // "123"
["a", "b", "c"](1..<3).joined(by: "-");  // "b-c"
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### field `last`

```kestrel
public var last: Optional[&T] where T: Copyable { get }
```

Lends the last element in place, or `.None` for an empty collection.
O(1).

Read-only — to remove the last element from an `Array`, use
`popLast()`.

##### Examples

```
[1, 2, 3].last;  // Some(3)
[].last;          // None
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `lastIndex`

```kestrel
public func lastIndex(where: some (T) -> Bool) -> Int64? where T: Copyable
```

Index of the last element matching `predicate`, or `None`. O(n).

Scans from the back; short-circuits on the first match.

##### Examples

```
[1, 2, 3, 2, 1].lastIndex(where: { it == 2 });  // Some(3)
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `lastIndex`

```kestrel
public func lastIndex(of: T) -> Int64? where T: Equatable, T: Copyable
```

Index of the last element equal to `element`, or `None`. O(n).

##### Examples

```
[1, 2, 3, 2].lastIndex(of: 2);  // Some(3)
[1, 2, 3].lastIndex(of: 5);      // None
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `lend`

```kestrel
public static func lend(start: consuming Pointer[T], count: consuming Int64) -> &Slice[T]
```

Lends the `count` elements starting at `start` as a slice.

##### Safety

`start` must point to `count` initialised elements that stay alive,
and aren't moved, for as long as the slice is used.

_Defined in `lang/std/collections/slice.ks`._

#### function `lendClamped`

```kestrel
internal func lendClamped(consuming Int64) -> Optional[&T]
```

Lends the element `xs(clamped: index)` names.

_Defined in `lang/std/collections/slice.ks`._

#### function `lendMutating`

```kestrel
public static func lendMutating(start: consuming Pointer[T], count: consuming Int64) -> &mutating Slice[T]
```

Like `lend(start:count:)`, for writing through.

##### Safety

As for `lend(start:count:)`, and nothing else may read or write
the elements while the slice is in use.

_Defined in `lang/std/collections/slice.ks`._

#### function `lendMutatingClamped`

```kestrel
internal mutating func lendMutatingClamped(consuming Int64) -> Optional[&mutating T]
```

Like `lendClamped`, lent mutably.

_Defined in `lang/std/collections/slice.ks`._

#### function `lendMutatingWithin`

```kestrel
internal mutating func lendMutatingWithin(Range[Int64]) -> &mutating Slice[T]
```

Like `lendWithin`, lent mutably.

_Defined in `lang/std/collections/slice.ks`._

#### function `lendMutatingWrapped`

```kestrel
internal mutating func lendMutatingWrapped(consuming Int64) -> Optional[&mutating T]
```

Like `lendWrapped`, lent mutably.

_Defined in `lang/std/collections/slice.ks`._

#### function `lendWithin`

```kestrel
internal func lendWithin(Range[Int64]) -> &Slice[T]
```

Lends the part of `range` that `xs(within: range)` names.

_Defined in `lang/std/collections/slice.ks`._

#### function `lendWrapped`

```kestrel
internal func lendWrapped(consuming Int64) -> Optional[&T]
```

Lends the element `xs(wrapped: index)` names.

_Defined in `lang/std/collections/slice.ks`._

#### function `map`

```kestrel
public func map[U]((T) -> U) -> Array[U] where T: Copyable
```

Maps every element through `transform` into a new array. O(n).

Pre-sizes the result buffer to `self.count`, so no growth steps. For
the lazy version that fuses into a chain, use `iter().map { ... }`.

##### Examples

```
[1, 2, 3].map { it * 2 };       // [2, 4, 6]
[1, 2, 3].map { it.format() };  // ["1", "2", "3"]
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `max`

```kestrel
public func max() -> Optional[&T] where T: Comparable, T: Copyable
```

Lends the largest element, or `None` if empty. O(n).

Ties go to the first occurrence.

##### Examples

```
[3, 1, 4].max();  // Some(4)
[].max();          // None
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `min`

```kestrel
public func min() -> Optional[&T] where T: Comparable, T: Copyable
```

Lends the smallest element, or `None` if empty. O(n).

Ties go to the first occurrence.

##### Examples

```
[3, 1, 4].min();  // Some(1)
[].min();          // None
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `partition`

```kestrel
public mutating func partition(by: some (T) -> Bool) -> Int64 where T: Copyable
```

Reorders the slice so every element matching `predicate` comes
first; returns how many match (the index of the first non-match).
Unstable.

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### field `pointer`

```kestrel
public var pointer: Pointer[T] { get }
```

Pointer to the first element.

_Defined in `lang/std/collections/slice.ks`._

#### function `prefix`

```kestrel
public func prefix(Int64) -> &Slice[T]
```

The first `count` elements. Panics if `count > self.count`.

_Defined in `lang/std/collections/slice.ks`._

#### function `randomElement`

```kestrel
public func randomElement(using: mutating some RandomNumberGenerator) -> T? where T: Copyable
```

A uniformly random element drawn from `rng`, or `.None` for an
empty collection. O(1).

Passing the same seeded generator reproduces the same picks —
use the no-argument overload for OS-entropy randomness.

##### Examples

```
var rng = Lcg64(seed: 42);
[1, 2, 3].randomElement(using: rng);  // deterministic for the seed
[].randomElement(using: rng);          // None
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `randomElement`

```kestrel
public func randomElement() -> T? where T: Copyable
```

A uniformly random element from `DefaultRandom`, or `.None` for an
empty collection. O(1).

##### Examples

```
["red", "green", "blue"].randomElement();  // e.g. Some("green")
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `reverse`

```kestrel
public mutating func reverse() where T: Copyable
```

Reverses the slice in place. O(n).

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### field `reversed`

```kestrel
public var reversed: ReversedView[T] where T: Copyable { get }
```

Multi-pass lazy view that reads back to front.

```
let v = [1, 2, 3].reversed;
v(0);           // 3
v.toOwned();    // [3, 2, 1]
```

_Defined in `lang/std/collections/views.ks`._

#### function `rotate`

```kestrel
public mutating func rotate(by: Int64) where T: Copyable
```

Rotates the slice left by `amount` (negative rotates right; the
amount wraps modulo `count`). Three-reversal algorithm: O(n) time,
O(1) space.

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `shuffle`

```kestrel
public mutating func shuffle(using: mutating some RandomNumberGenerator) where T: Copyable
```

Shuffles the slice in place with `rng` (Fisher-Yates: every
permutation equally likely for a uniform generator; a seeded `rng`
gives a deterministic shuffle).

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `shuffle`

```kestrel
public mutating func shuffle() where T: Copyable
```

Shuffles the slice in place with a fresh system RNG.

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `sort`

```kestrel
public mutating func sort(by: some (T, T) -> Bool) where T: Copyable
```

Sorts the slice in place with a `<`-style comparator. Introsort
(quicksort, heapsort past 2·log₂(n) depth, insertion sort for runs
of ≤ 16): O(n log n) worst case, unstable.

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `sort`

```kestrel
public mutating func sort[K](byKey: consuming (T) -> K) where K: Comparable, T: Copyable
```

Sorts the slice in place by an extracted `Comparable` key.

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `sort`

```kestrel
public mutating func sort() where T: Comparable
```

Sorts the slice in place, ascending (introsort; see `sort(by:)`).

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `sorted`

```kestrel
public func sorted() -> Array[T] where T: Comparable, T: Copyable
```

Returns a new sorted array; original unchanged. O(n log n).

##### Examples

```
let arr = [3, 1, 4, 1, 5];
arr.sorted();  // [1, 1, 3, 4, 5]
// arr is still [3, 1, 4, 1, 5]
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `split`

```kestrel
public func split(where: consuming (T) -> Bool) -> ArraySplitWhereView[T] where T: Copyable
```

Multi-pass lazy view over the segments between elements matching
`predicate`. The matching elements are dropped.

_Defined in `lang/std/collections/views.ks`._

#### function `split`

```kestrel
public func split(by: T) -> ArraySplitView[T] where T: Equatable, T: Copyable
```

Multi-pass lazy view over the segments between occurrences of
`separator`. `toOwned()` copies them into owned arrays.

```
[1, 0, 2, 0, 3].split(by: 0).toOwned();   // [[1], [2], [3]]
```

_Defined in `lang/std/collections/views.ks`._

#### function `starts`

```kestrel
public func starts(with: &Slice[T]) -> Bool where T: Equatable, T: Copyable
```

`true` if the leading elements match `prefix`. O(k) where k is
the prefix length. Accepts anything that lends a `Slice[T]`.

##### Examples

```
[1, 2, 3].starts(with: [1, 2]);     // true
[1, 2, 3].starts(with: [2, 3]);     // false
[1, 2, 3].starts(with: []);          // true (vacuous)
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### subscript `subscript`

```kestrel
public subscript[I](I) -> I.SliceOutput where I: SliceIndex[T] { ref mutating ref }
```

Element access and sub-slicing, in place: `s(2)` is a reference to
an element, `s(1..<3)` a narrower slice of the same elements. Panics
when the index or range doesn't fit.

_Defined in `lang/std/collections/slice.ks`._

#### subscript `subscript`

```kestrel
public subscript[I](unchecked: I) -> I.SliceOutput where I: SliceIndex[T] { ref mutating ref }
```

Like `self(index)`, without the bounds check.

##### Safety

`index` must be in range. Out of range is undefined behavior.

_Defined in `lang/std/collections/slice.ks`._

#### subscript `subscript`

```kestrel
public subscript[I](checked: I) -> I.SliceOutput? where I: SliceIndex[T] { ref mutating ref }
```

Like `self(index)`, but the place may not exist: `.None` instead of
a panic when out of range. Reading copies the element out (`T?`) or
lends the slice; `if let .Some(&mutating v) = s(checked: i)` writes
in place.

_Defined in `lang/std/collections/slice.ks`._

#### subscript `subscript`

```kestrel
public subscript(clamped: Int64) -> T? { ref mutating ref }
```

The element at `index` saturated into `0..<count`, in place, or
`.None` for an empty slice.

_Defined in `lang/std/collections/slice.ks`._

#### subscript `subscript`

```kestrel
public subscript[R](within: R) -> Slice[T] where R: SeqRange { ref mutating ref }
```

The part of `range` that lies within the slice, in place (always
valid, possibly empty).

_Defined in `lang/std/collections/slice.ks`._

#### subscript `subscript`

```kestrel
public subscript(wrapped: Int64) -> T? { ref mutating ref }
```

The element at `index` modulo `count` (negative indices count from
the end), in place, or `.None` for an empty slice.

_Defined in `lang/std/collections/slice.ks`._

#### function `suffix`

```kestrel
public func suffix(Int64) -> &Slice[T]
```

The last `count` elements. Panics if `count > self.count`.

_Defined in `lang/std/collections/slice.ks`._

#### function `swap`

```kestrel
public mutating func swap(at: Int64, with: Int64) where T: Copyable
```

Swaps elements `i` and `j` of the slice. Panics if either is out of
range.

_Defined in `lang/std/collections/slice_algorithms.ks`._

#### function `toOwned`

```kestrel
public func toOwned() -> Array[T] where T: Copyable
```

An owned copy of the elements.

_Defined in `lang/std/collections/slice.ks`._

#### function `unique`

```kestrel
public func unique() -> Array[T] where T: Hashable, T: Copyable
```

Returns a new array with duplicates removed, preserving
first-occurrence order. O(n) expected: seen elements go in a `Set`.

To remove only adjacent repeats, use `dedup()` / `deduped()`.

##### Examples

```
[1, 2, 1, 3, 2, 4].unique();  // [1, 2, 3, 4]
```

_Defined in `lang/std/collections/slice_methods.ks`._

#### function `windows`

```kestrel
public func windows(of: Int64) -> WindowsView[T] where T: Copyable
```

Multi-pass lazy view over overlapping `size`-sized sliding windows.
Empty when there are fewer than `size` elements. Panics if
`size <= 0`.

```
[1, 2, 3, 4].windows(of: 2).count;   // 3
```

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterable`

_Conditional: `where T: Copyable`._

#### typealias `Item`

```kestrel
type Item = T where T: Copyable
```

_Defined in `lang/std/collections/slice.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = UnsafeSliceIterator[T] where T: Copyable
```

_Defined in `lang/std/collections/slice.ks`._

#### function `iter`

```kestrel
public func iter() -> UnsafeSliceIterator[T] where T: Copyable
```

Forward iterator over the elements.

_Defined in `lang/std/collections/slice.ks`._

### Implements `Equatable`

_Conditional: `where T: Equatable`._

#### function `isEqual`

```kestrel
public func isEqual(to: Self) -> Bool where T: Equatable, T: Copyable
```

Element-wise equality. O(n).

Short-circuits on the first mismatch. Order matters.

##### Examples

```
[1, 2, 3].isEqual(to: [1, 2, 3]);  // true
[1, 2, 3].isEqual(to: [3, 2, 1]);  // false
```

_Defined in `lang/std/collections/slice_methods.ks`._

### Implements `Formattable`

_Conditional: `where T: Formattable`._

#### function `format`

```kestrel
public func format(into: mutating some Formatter, FormatOptions) where T: Formattable, T: Copyable
```

Renders as `"[e1, e2, ...]"`. Empty collections render as `"[]"`.

##### Examples

```
[1, 2, 3].format();  // "[1, 2, 3]"
[].format();          // "[]"
```

_Defined in `lang/std/collections/slice_methods.ks`._

### Implements `ArrayMatchable`

_Conditional: `where T: Copyable`._

#### typealias `Element`

```kestrel
type Element = T where T: Copyable
```

_Defined in `lang/std/collections/slice.ks`._

#### typealias `Rest`

```kestrel
type Rest = &Slice[T] where T: Copyable
```

_Defined in `lang/std/collections/slice.ks`._

## protocol `SliceIndex`

```kestrel
public protocol SliceIndex[T]
```

An index into a `Slice[T]`: an `Int64` lends an element (`&T`), a range
lends a narrower `Slice[T]`.

The requirements are static so the lent reference is rooted at `base`
(a method's returned reference is rooted at its receiver, which would be
the index).

_Defined in `lang/std/collections/slice.ks`._

### Members

#### typealias `SliceOutput`

```kestrel
type SliceOutput
```

_Defined in `lang/std/collections/slice.ks`._

#### function `lend`

```kestrel
static func lend(consuming Self, Slice[T]) -> &SliceOutput
```

_Defined in `lang/std/collections/slice.ks`._

#### function `lendChecked`

```kestrel
static func lendChecked(consuming Self, Slice[T]) -> Optional[&SliceOutput]
```

`.None` when the index or range doesn't fit.

_Defined in `lang/std/collections/slice.ks`._

#### function `lendMutating`

```kestrel
static func lendMutating(consuming Self, mutating Slice[T]) -> &mutating SliceOutput
```

_Defined in `lang/std/collections/slice.ks`._

#### function `lendMutatingChecked`

```kestrel
static func lendMutatingChecked(consuming Self, mutating Slice[T]) -> Optional[&mutating SliceOutput]
```

_Defined in `lang/std/collections/slice.ks`._

#### function `lendMutatingUnchecked`

```kestrel
static func lendMutatingUnchecked(consuming Self, mutating Slice[T]) -> &mutating SliceOutput
```

_Defined in `lang/std/collections/slice.ks`._

#### function `lendUnchecked`

```kestrel
static func lendUnchecked(consuming Self, Slice[T]) -> &SliceOutput
```

_Defined in `lang/std/collections/slice.ks`._

## struct `SortedDictionary`

```kestrel
public struct SortedDictionary[K, V] where K: Comparable { /* private fields */ }
```

A map that keeps its keys sorted.

Iteration, `keys`, `values` and formatting all follow ascending key
order, whatever order the keys were inserted in. Because the keys
are ordered you can also ask for the smallest and largest entries,
the nearest key at or around a probe, and every entry within a
range. Keys only need to be `Comparable`, not `Hashable`.

Reach for `Dictionary` when you only need lookups, and for
`OrderedDictionary` when you need insertion order.

### Examples

```
var scores: SortedDictionary[String, Int64] = ["mango": 3, "apple": 1];
scores.insert("kiwi", 2);
scores.keys;                      // ["apple", "kiwi", "mango"]
scores.first;                     // Some(("apple", 1))
scores.entry(atOrAfter: "b");     // Some(("kiwi", 2))
scores.entries(from: "b", upTo: "m");  // [("kiwi", 2)]
```

### Representation

A B-tree with minimum degree 6, stored as an `Array` of nodes that
refer to their children by index. Slots freed by removals are kept
in `freeSlots` and reused by later inserts. `root` is `-1` when the
dictionary is empty.

### Guarantees

- Lookup, insert and remove are O(log n).
- `first`, `last`, `entry(atOrAfter:)` and `entry(atOrBefore:)` are
  O(log n).
- Full iteration is O(n); `entries(from:upTo:)` is O(log n + k) for
  `k` results.
- Copies share storage until one side is mutated (the node array is
  copy-on-write).

_Defined in `lang/std/collections/sorted_dictionary.ks`._

### Members

#### initializer `Empty`

```kestrel
public init()
```

Creates an empty sorted dictionary with no allocation.

##### Examples

```
let d = SortedDictionary[String, Int64]();
d.count;  // 0
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### initializer `From Pairs`

```kestrel
public init[I](from: I) where I: Iterable, I: not Static, I.Item == (K, V)
```

Creates a sorted dictionary from the `(key, value)` pairs an
iterable produces. A repeated key takes the last value.

##### Examples

```
let d = SortedDictionary(from: [("b", 1), ("a", 2), ("b", 3)]);
d.keys;  // ["a", "b"]
d("b");  // Some(3)
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### initializer `From Storage`

```kestrel
init(nodes: Array[SortedNode[K, V]], freeSlots: Array[Int64], root: Int64, size: Int64)
```

Wraps already-consistent fields. Internal.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### subscript `Key`

```kestrel
public subscript(K) -> V? { get set }
```

The value stored under `key`, or `null` when absent.

Assigning `.Some(v)` inserts or replaces; assigning `.None`
removes the key.

##### Examples

```
var d: SortedDictionary[String, Int64] = ["a": 1];
d("a");             // Some(1)
d("b") = .Some(2);
d("a") = .None;
d.keys;             // ["b"]
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### subscript `Key With Default`

```kestrel
public subscript(K, default: V) -> V { get }
```

The value stored under `key`, or `defaultValue` when absent.

##### Examples

```
let d: SortedDictionary[String, Int64] = ["a": 1];
d("z", default: 0);  // 0
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `allocate`

```kestrel
mutating func allocate(SortedNode[K, V]) -> Int64
```

Stores `node` in a free slot (or a new one) and returns its index.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `clear`

```kestrel
public mutating func clear()
```

Removes every entry and frees all nodes.

##### Examples

```
var d: SortedDictionary[String, Int64] = ["a": 1];
d.clear();
d.isEmpty;  // true
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `contains`

```kestrel
public func contains(K) -> Bool
```

Returns `true` if `key` is present. O(log n).

##### Examples

```
let d: SortedDictionary[String, Int64] = ["a": 1];
d.contains("a");  // true
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

The number of entries. O(1).

##### Examples

```
let d: SortedDictionary[String, Int64] = ["a": 1, "b": 2];
d.count;  // 2
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `entries`

```kestrel
public func entries(from: K, upTo: K) -> Array[(K, V)]
```

Returns the entries whose keys fall in `lower..<upper`, in
ascending order. O(log n + k) for `k` results.

##### Examples

```
let d: SortedDictionary[Int64, String] = [1: "a", 5: "b", 9: "c"];
d.entries(from: 2, upTo: 9);  // [(5, "b")]
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `entry`

```kestrel
public func entry(atOrAfter: K) -> (K, V)?
```

Returns the entry with the smallest key `>= key`, or `null` when
every key is smaller. O(log n).

##### Examples

```
let d: SortedDictionary[Int64, String] = [10: "a", 20: "b"];
d.entry(atOrAfter: 15);  // Some((20, "b"))
d.entry(atOrAfter: 20);  // Some((20, "b"))
d.entry(atOrAfter: 25);  // null
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `entry`

```kestrel
public func entry(atOrBefore: K) -> (K, V)?
```

Returns the entry with the largest key `<= key`, or `null` when
every key is larger. O(log n).

##### Examples

```
let d: SortedDictionary[Int64, String] = [10: "a", 20: "b"];
d.entry(atOrBefore: 15);  // Some((10, "a"))
d.entry(atOrBefore: 5);   // null
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `fillChild`

```kestrel
mutating func fillChild(of: Int64, at: Int64) -> Int64
```

Brings `children(i)` of `parent` up to at least `t` keys by
borrowing from a sibling or merging with one. Returns the slot
the caller should descend into, which moves left by one when the
child was merged into its left sibling.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `find`

```kestrel
func find(K) -> (Int64, Int64)?
```

Locates `key`, returning `(node, index)` when present.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `first`

```kestrel
public var first: (K, V)? { get }
```

The entry with the smallest key, or `null` when empty. O(log n).

##### Examples

```
let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
d.first;  // Some(("a", 2))
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `freeSlots`

```kestrel
var freeSlots: Array[Int64]
```

Indices of slots in `nodes` that hold no live node.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `insert`

```kestrel
public mutating func insert(K, V) -> V?
```

Inserts `value` under `key`, returning the value it replaced.
O(log n).

##### Examples

```
var d = SortedDictionary[String, Int64]();
d.insert("a", 1);  // null
d.insert("a", 2);  // Some(1)
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `insertNonFull`

```kestrel
mutating func insertNonFull(startingAt: Int64, K, V)
```

Inserts a key known to be absent into the subtree at `start`,
whose root is known not to be full. Splits each full child
before descending into it, so a leaf always has room.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

`true` when the dictionary has no entries. O(1).

##### Examples

```
SortedDictionary[String, Int64]().isEmpty;  // true
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `keys`

```kestrel
public var keys: Array[K] { get }
```

The keys in ascending order. Allocates a new array; O(n).

##### Examples

```
let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
d.keys;  // ["a", "b"]
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `last`

```kestrel
public var last: (K, V)? { get }
```

The entry with the largest key, or `null` when empty. O(log n).

##### Examples

```
let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
d.last;  // Some(("b", 1))
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `maxEntry`

```kestrel
func maxEntry(below: Int64) -> (K, V)
```

The largest entry in the subtree rooted at `n`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `mergeChildren`

```kestrel
mutating func mergeChildren(of: Int64, at: Int64)
```

Merges `children(i + 1)` and the separator `keys(i)` into
`children(i)`, then frees the right child.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `minEntry`

```kestrel
func minEntry(below: Int64) -> (K, V)
```

The smallest entry in the subtree rooted at `n`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `nodes`

```kestrel
var nodes: Array[SortedNode[K, V]]
```

Every node slot, live or free. Internal rather than private so
the conditional extensions below can walk the tree.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `popFirst`

```kestrel
public mutating func popFirst() -> (K, V)?
```

Removes and returns the entry with the smallest key, or `null`
when empty. O(log n).

##### Examples

```
var d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
d.popFirst();  // Some(("a", 2))
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `popLast`

```kestrel
public mutating func popLast() -> (K, V)?
```

Removes and returns the entry with the largest key, or `null`
when empty. O(log n).

##### Examples

```
var d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
d.popLast();  // Some(("b", 1))
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `put`

```kestrel
mutating func put(Int64, SortedNode[K, V])
```

Writes `node` back into slot `n`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `release`

```kestrel
mutating func release(Int64)
```

Blanks slot `n` and returns it to the free list.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `remove`

```kestrel
public mutating func remove(K) -> V?
```

Removes `key`, returning its value, or `null` when absent.
O(log n).

##### Examples

```
var d: SortedDictionary[String, Int64] = ["a": 1, "b": 2];
d.remove("a");  // Some(1)
d.keys;         // ["b"]
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `removeExisting`

```kestrel
mutating func removeExisting(K)
```

Removes a key known to be present, top-down. Before descending
into a child it makes sure the child has at least `t` keys, so a
removal never leaves a non-root node under the minimum.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `replaceEntry`

```kestrel
mutating func replaceEntry(in: Int64, at: Int64, with: (K, V))
```

Overwrites the entry at `keys(i)` of node `n`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `root`

```kestrel
var root: Int64
```

Index of the root node, or `-1` when empty.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `rotateLeft`

```kestrel
mutating func rotateLeft(of: Int64, at: Int64)
```

Moves one key from `children(i + 1)` through the parent separator
onto the end of `children(i)`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `rotateRight`

```kestrel
mutating func rotateRight(of: Int64, at: Int64)
```

Moves one key from `children(i)` through the parent separator
into the front of `children(i + 1)`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `size`

```kestrel
var size: Int64
```

Number of entries.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `splitChild`

```kestrel
mutating func splitChild(of: Int64, at: Int64)
```

Splits the full child `children(i)` of `parent` in two, moving
its median key up into `parent` at `i`. `parent` must not be full.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `take`

```kestrel
mutating func take(Int64) -> SortedNode[K, V]
```

Moves node `n` out of its slot, leaving an empty node behind, so
the caller holds the only reference and can mutate its arrays
without a copy-on-write copy. Pair with `put`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `values`

```kestrel
public var values: Array[V] { get }
```

The values in ascending order of their keys. Allocates a new
array; O(n).

##### Examples

```
let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
d.values;  // [2, 1]
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = (K, V)
```

`Iterable` element type — a `(key, value)` tuple.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = SortedDictionaryIterator[K, V]
```

Iterator type returned by `iter()`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `iter`

```kestrel
public func iter() -> SortedDictionaryIterator[K, V]
```

Iterates `(key, value)` pairs in ascending key order.

##### Examples

```
let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
for (k, v) in d { }  // ("a", 2), then ("b", 1)
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `iter`

```kestrel
public func iter(from: K) -> SortedDictionaryIterator[K, V]
```

Iterates `(key, value)` pairs in ascending key order, starting
at the smallest key `>= lower`. Seeking is O(log n).

##### Examples

```
let d: SortedDictionary[Int64, String] = [1: "a", 5: "b", 9: "c"];
for (k, v) in d.iter(from: 4) { }  // (5, "b"), then (9, "c")
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

### Implements `Cloneable`

#### function `clone`

```kestrel
public func clone() -> SortedDictionary[K, V]
```

Returns a copy that shares storage until either side is mutated.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

### Implements `Equatable`

_Conditional: `where K: Comparable, V: Equatable`._

#### function `isEqual`

```kestrel
public func isEqual(to: SortedDictionary[K, V]) -> Bool where K: Comparable, V: Equatable
```

Returns `true` if both hold the same keys with equal values.

##### Examples

```
let a: SortedDictionary[String, Int64] = ["a": 1, "b": 2];
let b: SortedDictionary[String, Int64] = ["b": 2, "a": 1];
a == b;  // true — insertion order doesn't matter
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

### Implements `Formattable`

_Conditional: `where K: Comparable, K: Formattable, V: Formattable`._

#### function `format`

```kestrel
public func format(into: mutating some Formatter, FormatOptions) where K: Comparable, K: Formattable, V: Formattable
```

Writes `[k1: v1, k2: v2]` in key order; `[:]` when empty.

##### Examples

```
let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
"\(d)";  // "[a: 2, b: 1]"
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

### Implements `_ExpressibleByDictionaryLiteral`

_Conditional: `where K: Comparable`._

#### typealias `Key`

```kestrel
type Key = K where K: Comparable
```

Key type for the literal protocol — matches `K`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### typealias `Value`

```kestrel
type Value = V where K: Comparable
```

Value type for the literal protocol — matches `V`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

### Implements `ExpressibleByDictionaryLiteral`

_Conditional: `where K: Comparable`._

### Implements `Defaultable`

_Conditional: `where K: Comparable`._

## struct `SortedDictionaryIterator`

```kestrel
public struct SortedDictionaryIterator[K, V] { /* private fields */ }
```

Iterator over a `SortedDictionary`'s entries in ascending key order.

Holds its own copy-on-write share of the tree, so mutating the
dictionary while iterating cannot invalidate it; the iterator keeps
seeing the entries as they were when it was created.

### Representation

`stack` is the path from the root to the next entry, as
`(node, nextKeyIndex)` pairs. The top of the stack is the node that
yields next.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

### Members

#### initializer `init`

```kestrel
init(nodes: Array[SortedNode[K, V]], root: Int64)
```

Starts before the smallest key.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### initializer `init`

```kestrel
init(nodes: Array[SortedNode[K, V]], stack: Array[(Int64, Int64)])
```

Resumes from an already-built path. Used by
`SortedDictionary.iter(from:)`, which seeks with `Comparable`.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `nodes`

```kestrel
var nodes: Array[SortedNode[K, V]]
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `pushLeftmost`

```kestrel
mutating func pushLeftmost(from: Int64)
```

Pushes `n` and its chain of first children, so the smallest key
of the subtree is on top.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### field `stack`

```kestrel
var stack: Array[(Int64, Int64)]
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = (K, V)
```

_Defined in `lang/std/collections/sorted_dictionary.ks`._

#### function `next`

```kestrel
public mutating func next() -> (K, V)?
```

Returns the next entry in ascending key order, or `null` when
every entry has been yielded.

_Defined in `lang/std/collections/sorted_dictionary.ks`._

## struct `SortedSet`

```kestrel
public struct SortedSet[T] where T: Comparable { /* private fields */ }
```

A set that keeps its elements sorted.

Iteration and formatting follow ascending order. Because elements
are ordered you can ask for the smallest and largest, the nearest
element at or around a probe, and every element within a range.
Elements only need to be `Comparable`, not `Hashable`.

### Examples

```
var s: SortedSet[Int64] = [30, 10, 20];
s.insert(15);
s.toArray();                        // [10, 15, 20, 30]
s.first;                            // Some(10)
s.element(atOrAfter: 16);           // Some(20)
s.elements(from: 12, upTo: 30);     // [15, 20]
```

### Representation

A `SortedDictionary[T, Unit]`, the same way `Set` wraps
`Dictionary`. All the B-tree logic lives in `SortedDictionary`.

### Guarantees

- `contains`, `insert` and `remove` are O(log n).
- `first`, `last`, `element(atOrAfter:)` and `element(atOrBefore:)`
  are O(log n).
- Union, intersection and difference are O(n + m) merges plus
  O(log) inserts for the result.
- Copies share storage until one side is mutated.

_Defined in `lang/std/collections/sorted_set.ks`._

### Members

#### typealias `Element`

```kestrel
type Element = T where T: Comparable
```

`ExpressibleByArrayLiteral` element type — equals `T`.

_Defined in `lang/std/collections/sorted_set.ks`._

#### initializer `Empty`

```kestrel
public init()
```

Creates an empty sorted set with no allocation.

##### Examples

```
let s = SortedSet[Int64]();
s.count;  // 0
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### initializer `From Elements`

```kestrel
public init[I](from: I) where I: Iterable, I: not Static, I.Item == T
```

Creates a sorted set from the elements an iterable produces.
Duplicates are dropped.

##### Examples

```
let s = SortedSet(from: [3, 1, 3, 2]);
s.toArray();  // [1, 2, 3]
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### initializer `From Storage`

```kestrel
init(storage: SortedDictionary[T, Unit])
```

Wraps an existing tree. Internal.

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `clear`

```kestrel
public mutating func clear()
```

Removes every element.

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `contains`

```kestrel
public func contains(T) -> Bool
```

Returns `true` if `element` is in the set. O(log n).

##### Examples

```
let s: SortedSet[Int64] = [1, 2];
s.contains(2);  // true
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### field `count`

```kestrel
public var count: Int64 { get }
```

The number of elements. O(1).

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `difference`

```kestrel
public func difference(SortedSet[T]) -> SortedSet[T]
```

Returns the elements of `self` that are not in `other`.

##### Examples

```
let a: SortedSet[Int64] = [1, 2];
let b: SortedSet[Int64] = [2, 3];
a.difference(b).toArray();  // [1]
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `element`

```kestrel
public func element(atOrAfter: T) -> T?
```

Returns the smallest element `>= element`, or `null` when every
element is smaller. O(log n).

##### Examples

```
let s: SortedSet[Int64] = [10, 20];
s.element(atOrAfter: 15);  // Some(20)
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `element`

```kestrel
public func element(atOrBefore: T) -> T?
```

Returns the largest element `<= element`, or `null` when every
element is larger. O(log n).

##### Examples

```
let s: SortedSet[Int64] = [10, 20];
s.element(atOrBefore: 15);  // Some(10)
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `elements`

```kestrel
public func elements(from: T, upTo: T) -> Array[T]
```

Returns the elements in `lower..<upper`, ascending. O(log n + k)
for `k` results.

##### Examples

```
let s: SortedSet[Int64] = [1, 5, 9];
s.elements(from: 2, upTo: 9);  // [5]
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### field `first`

```kestrel
public var first: T? { get }
```

The smallest element, or `null` when empty. O(log n).

##### Examples

```
let s: SortedSet[Int64] = [3, 1, 2];
s.first;  // Some(1)
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `insert`

```kestrel
public mutating func insert(T) -> Bool
```

Inserts `element`, returning `true` if it was not already
present. O(log n).

##### Examples

```
var s = SortedSet[Int64]();
s.insert(1);  // true
s.insert(1);  // false
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `intersection`

```kestrel
public func intersection(SortedSet[T]) -> SortedSet[T]
```

Returns the elements in both sets.

##### Examples

```
let a: SortedSet[Int64] = [1, 2];
let b: SortedSet[Int64] = [2, 3];
a.intersection(b).toArray();  // [2]
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

`true` when the set has no elements. O(1).

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `isSubset`

```kestrel
public func isSubset(of: SortedSet[T]) -> Bool
```

Returns `true` if every element of `self` is in `other`.

##### Examples

```
let a: SortedSet[Int64] = [1];
let b: SortedSet[Int64] = [1, 2];
a.isSubset(of: b);  // true
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### field `last`

```kestrel
public var last: T? { get }
```

The largest element, or `null` when empty. O(log n).

##### Examples

```
let s: SortedSet[Int64] = [3, 1, 2];
s.last;  // Some(3)
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `popFirst`

```kestrel
public mutating func popFirst() -> T?
```

Removes and returns the smallest element, or `null` when empty.

##### Examples

```
var s: SortedSet[Int64] = [2, 1];
s.popFirst();  // Some(1)
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `popLast`

```kestrel
public mutating func popLast() -> T?
```

Removes and returns the largest element, or `null` when empty.

##### Examples

```
var s: SortedSet[Int64] = [2, 1];
s.popLast();  // Some(2)
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `remove`

```kestrel
public mutating func remove(T) -> T?
```

Removes `element`, returning it if it was present. O(log n).

##### Examples

```
var s: SortedSet[Int64] = [1, 2];
s.remove(1);  // Some(1)
s.remove(1);  // null
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### field `storage`

```kestrel
var storage: SortedDictionary[T, Unit]
```

The backing tree; values are the zero-size `Unit`.

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `toArray`

```kestrel
public func toArray() -> Array[T]
```

Returns the elements as an ascending array. O(n).

##### Examples

```
let s: SortedSet[Int64] = [3, 1, 2];
s.toArray();  // [1, 2, 3]
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `union`

```kestrel
public func union(SortedSet[T]) -> SortedSet[T]
```

Returns the elements in either set.

##### Examples

```
let a: SortedSet[Int64] = [1, 2];
let b: SortedSet[Int64] = [2, 3];
a.union(b).toArray();  // [1, 2, 3]
```

_Defined in `lang/std/collections/sorted_set.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = T
```

`Iterable` element type.

_Defined in `lang/std/collections/sorted_set.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = SortedSetIterator[T]
```

Iterator type returned by `iter()`.

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `iter`

```kestrel
public func iter() -> SortedSetIterator[T]
```

Iterates the elements in ascending order.

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `iter`

```kestrel
public func iter(from: T) -> SortedSetIterator[T]
```

Iterates the elements in ascending order, starting at the
smallest element `>= lower`.

##### Examples

```
let s: SortedSet[Int64] = [1, 5, 9];
for x in s.iter(from: 4) { }  // 5, then 9
```

_Defined in `lang/std/collections/sorted_set.ks`._

### Implements `Cloneable`

#### function `clone`

```kestrel
public func clone() -> SortedSet[T]
```

Returns a copy that shares storage until either side is mutated.

_Defined in `lang/std/collections/sorted_set.ks`._

### Implements `Equatable`

_Conditional: `where T: Comparable`._

#### function `isEqual`

```kestrel
public func isEqual(to: SortedSet[T]) -> Bool where T: Comparable
```

Returns `true` if both sets hold the same elements.

##### Examples

```
let a: SortedSet[Int64] = [1, 2];
let b: SortedSet[Int64] = [2, 1];
a == b;  // true
```

_Defined in `lang/std/collections/sorted_set.ks`._

### Implements `Formattable`

_Conditional: `where T: Comparable, T: Formattable`._

#### function `format`

```kestrel
public func format(into: mutating some Formatter, FormatOptions) where T: Comparable, T: Formattable
```

Writes `{e1, e2, ...}` in ascending order; `{}` when empty.

##### Examples

```
let s: SortedSet[Int64] = [3, 1, 2];
"\(s)";  // "{1, 2, 3}"
```

_Defined in `lang/std/collections/sorted_set.ks`._

### Implements `ExpressibleByArrayLiteral`

_Conditional: `where T: Comparable`._

## struct `SortedSetIterator`

```kestrel
public struct SortedSetIterator[T] { /* private fields */ }
```

Iterator over a `SortedSet`'s elements in ascending order.

Wraps the backing `SortedDictionary`'s iterator and drops the unit
value, so it shares that iterator's copy-on-write snapshot behavior.

_Defined in `lang/std/collections/sorted_set.ks`._

### Members

#### initializer `init`

```kestrel
init(inner: SortedDictionaryIterator[T, Unit])
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### field `inner`

```kestrel
var inner: SortedDictionaryIterator[T, Unit]
```

_Defined in `lang/std/collections/sorted_set.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = T
```

_Defined in `lang/std/collections/sorted_set.ks`._

#### function `next`

```kestrel
public mutating func next() -> T?
```

Returns the next element in ascending order, or `null` at the end.

_Defined in `lang/std/collections/sorted_set.ks`._

## struct `ValuesIterator`

```kestrel
public struct ValuesIterator[K, V, A = GlobalAllocator] where K: Hashable, A: Allocator { /* private fields */ }
```

Single-pass iterator yielding only the values of a dictionary.

Wraps a `DictionaryIterator[K, V, A]` and discards the key half of
each entry. Order matches the underlying entry iteration and is
unspecified.

### Examples

```
var it = ["a": 1, "b": 2].values.iter();
it.next();  // Some(1)  — order unspecified
it.next();  // Some(2)
it.next();  // None
```

### Representation

Wraps a `DictionaryIterator[K, V, A]`.

### Memory Model

Value type. Aliases dictionary storage; do not retain across
mutations.

_Defined in `lang/std/collections/dictionary.ks`._

### Members

#### initializer `From Dict`

```kestrel
public init(dictIter: DictionaryIterator[K, V, A])
```

Wraps a `DictionaryIterator` to yield only its values.

Prefer `ValuesView.iter()` over calling this directly.

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = V
```

Element type yielded by `next()` — `V`.

_Defined in `lang/std/collections/dictionary.ks`._

#### function `next`

```kestrel
public mutating func next() -> V?
```

Returns the next value, or `None` when the underlying iterator
is exhausted.

##### Examples

```
var it = ["a": 1].values.iter();
it.next();  // Some(1)
it.next();  // None
```

_Defined in `lang/std/collections/dictionary.ks`._

## struct `ValuesView`

```kestrel
public struct ValuesView[K, V, A = GlobalAllocator] where K: Hashable, A: Allocator { /* private fields */ }
```

Lazy `Iterable` view over the values of a dictionary.

Returned by `Dictionary.values`. Constructing the view is O(1) —
it stores the bucket pointer and capacity. The view is invalidated
by any mutation that may reallocate.

### Examples

```
let dict = ["a": 1, "b": 2];
for v in dict.values { print(v) }
let sum = dict.values.iter().sum();
```

### Representation

A share of the source dictionary's storage.

### Memory Model

Holds a share of the storage (one refcount), so the view stays valid
after the dictionary changes or is dropped, and sees it unchanged.

_Defined in `lang/std/collections/dictionary.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = V
```

`Iterable` element type — `V`.

_Defined in `lang/std/collections/dictionary.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = ValuesIterator[K, V, A]
```

Concrete iterator type returned by `iter()`.

_Defined in `lang/std/collections/dictionary.ks`._

#### function `iter`

```kestrel
public func iter() -> ValuesIterator[K, V, A]
```

Returns a fresh `ValuesIterator[K, V, A]` over the view.

Each call returns a new iterator starting at the beginning of
the bucket array.

_Defined in `lang/std/collections/dictionary.ks`._

## struct `WindowsIterator`

```kestrel
public struct WindowsIterator[T] { /* private fields */ }
```

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterator`

#### typealias `Item`

```kestrel
type Item = &Slice[T]
```

_Defined in `lang/std/collections/views.ks`._

#### function `next`

```kestrel
public mutating func next() -> Optional[&Slice[T]]
```

_Defined in `lang/std/collections/views.ks`._

## struct `WindowsView`

```kestrel
public struct WindowsView[T] { /* private fields */ }
```

Multi-pass lazy view over overlapping fixed-size sliding windows.

_Defined in `lang/std/collections/views.ks`._

### Members

#### field `count`

```kestrel
public var count: Int64 { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `first`

```kestrel
public var first: Optional[&Slice[T]] { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `isEmpty`

```kestrel
public var isEmpty: Bool { get }
```

_Defined in `lang/std/collections/views.ks`._

#### field `last`

```kestrel
public var last: Optional[&Slice[T]] { get }
```

_Defined in `lang/std/collections/views.ks`._

#### subscript `subscript`

```kestrel
public subscript(Int64) -> Slice[T] { ref }
```

Window `index`. Panics when out of range.

_Defined in `lang/std/collections/views.ks`._

#### function `toOwned`

```kestrel
public func toOwned() -> Array[Array[T]]
```

Copies every window into an owned array.

_Defined in `lang/std/collections/views.ks`._

### Implements `Iterable`

#### typealias `Item`

```kestrel
type Item = &Slice[T]
```

_Defined in `lang/std/collections/views.ks`._

#### typealias `TargetIterator`

```kestrel
type TargetIterator = WindowsIterator[T]
```

_Defined in `lang/std/collections/views.ks`._

#### function `iter`

```kestrel
public func iter() -> WindowsIterator[T]
```

_Defined in `lang/std/collections/views.ks`._

