// Set[T] - hash set with COW (Copy-on-Write) semantics

module std.collections

import std.core.(Bool, Equatable, Cloneable, Hashable, Hasher, Defaultable, Addable, Comparable, Ordering)
import std.text.(Formattable, Formatter, FormatOptions, StringBuilder)
import std.numeric.(Int64)
import std.result.(Optional)
import std.iter.(Iterator, Iterable)
import std.collections.(Dictionary, DictionaryIterator, DefaultHasher)
import std.memory.(LiteralSlice, Allocator, GlobalAllocator)
import std.text.(String)
import std.core.(ExpressibleByArrayLiteral)

// ============================================================================
// INTERNAL TYPES
// ============================================================================

/// Zero-size placeholder used as the value type when storing a `Set`
/// inside a `Dictionary`.
///
/// `Set[T]` is implemented on top of `Dictionary[T, Unit]` — only the
/// keys carry information, so the value slot needs a type that
/// instances can be cheaply produced and compared. `Unit` provides
/// that: every instance is equal to every other, and `clone()` returns a
/// fresh one without copying anything meaningful. Internal-only;
/// users never see this type.
///
/// # Representation
///
/// Empty struct (zero bytes after layout).
struct Unit: Equatable, Cloneable {
    /// @name Empty
    /// Constructs the unique `Unit` value. There's nothing to
    /// initialize.
    init() {}

    /// All `Unit` instances compare equal — there's only one
    /// inhabitant.
    func isEqual(to other: Unit) -> Bool { true }
    /// Returns a fresh `Unit`. Trivial since the type carries no
    /// data.
    func clone() -> Unit { Unit() }
}

// ============================================================================
// SET ITERATOR
// ============================================================================

/// Single-pass forward iterator over the elements of a `Set[T, H, A]`.
///
/// Returned by `Set.iter()`. Wraps the underlying
/// `DictionaryIterator[T, Unit, A]` and discards the (unused) value
/// half of each entry, yielding only the key. Iteration order
/// matches the underlying bucket layout and is unspecified.
///
/// # Examples
///
/// ```
/// let s: Set[Int64] = [1, 2, 3];
/// for item in s { print(item); }
/// ```
///
/// # Representation
///
/// Wraps a `DictionaryIterator[T, Unit, A]`.
///
/// # Memory Model
///
/// Value type. Aliases the source set's bucket array; do not retain
/// across mutations of the set.
public struct SetIterator[T, H = DefaultHasher, A = GlobalAllocator]: Iterator where T: Hashable, H: Hasher, H: Defaultable, A: Allocator {
    /// Element type yielded by `next()` — `T`.
    type Item = T

    /// The underlying entry iterator over the backing dictionary;
    /// only `pair.0` is read.
    private var dictIter: DictionaryIterator[T, Unit, A]

    /// @name From Dict
    /// Wraps a `DictionaryIterator` to yield only its keys.
    ///
    /// Low-level — prefer `Set.iter()` over calling this directly.
    public init(dictIter dictIter: DictionaryIterator[T, Unit, A]) {
        self.dictIter = dictIter;
    }

    /// Returns the next element, or `None` when the underlying
    /// iterator is exhausted.
    ///
    /// Once exhausted, the iterator stays exhausted.
    ///
    /// # Examples
    ///
    /// ```
    /// var it = Set(from: [1, 2]).iter();
    /// it.next();  // Some(1)  — order unspecified
    /// it.next();  // Some(2)
    /// it.next();  // None
    /// ```
    public mutating func next() -> T? {
        let maybePair = self.dictIter.next();
        if let .Some(pair) = maybePair {
            .Some(pair.0)
        } else {
            .None
        }
    }
}

// ============================================================================
// SET
// ============================================================================

/// An unordered hash set of unique elements, parameterized over the
/// hasher type `H` (defaults to `DefaultHasher`).
///
/// Backed by a `Dictionary[T, Unit, H, A]` — the dictionary's keys are
/// the set's elements, and `Unit` fills the value slot. Inherits
/// O(1) average-case lookup, insertion, and removal, plus
/// copy-on-write storage from the underlying dictionary: copying a
/// `Set` is O(1), with the deep clone deferred until either side
/// mutates. Iteration order is unspecified. For ordered or
/// associative-style storage, see `Array[T]` and `Dictionary[K, V]`.
///
/// # Examples
///
/// ```
/// var fruits: Set[String] = ["apple", "banana", "cherry"];
/// fruits.insert("date");
/// fruits.contains("apple");   // true
/// fruits.remove("banana");
///
/// let a: Set[Int64] = [1, 2, 3];
/// let b: Set[Int64] = [3, 4, 5];
/// a.union(b);                  // {1, 2, 3, 4, 5}
/// a.intersection(b);           // {3}
/// a.isSubset(of: b);           // false
/// ```
///
/// # Set Literals
///
/// Sets share array-literal syntax — you tell the compiler which one
/// you want via the type annotation:
///
/// ```
/// let empty: Set[Int64] = [];
/// let numbers: Set[Int64] = [1, 2, 3];
/// let strings: Set[String] = ["a", "b", "c"];
/// ```
///
/// # Hashing
///
/// Each element's hash is computed via `T: Hashable` and stored in the
/// underlying dictionary's bucket. The default, `DefaultHasher`, is
/// randomly keyed SipHash-1-3 (see `Dictionary`); write `Set[T, FastHasher]`
/// for the faster unkeyed hasher.
///
/// # Representation
///
/// One field, `dict: Dictionary[T, Unit, H, A]`. All set operations
/// delegate to the dictionary.
///
/// # Memory Model
///
/// Reference-counted storage with copy-on-write *value* semantics —
/// inherited from the backing `Dictionary`. Copying a `Set` is O(1)
/// and shares storage; the next mutation triggers the deep clone so
/// the change is invisible to other copies.
///
/// # Guarantees
///
/// - Elements are unique by `Hashable`/`Equatable` equality.
/// - Iteration order is **not** specified.
/// - Operations marked O(1) are amortized; the underlying dictionary
///   resizes geometrically.
public struct Set[T, H = DefaultHasher, A = GlobalAllocator]: Iterable, Cloneable where T: Hashable, H: Hasher, H: Defaultable, A: Allocator {
    /// `Iterable` element type — `T`.
    type Item = T
    /// Concrete iterator type returned by `iter()`.
    type TargetIterator = SetIterator[T, H, A]

    /// Backing dictionary. Keys are the set's elements; values are
    /// always `Unit()`.
    var dict: Dictionary[T, Unit, H, A]

    // ========================================================================
    // INITIALIZERS
    // ========================================================================

    /// @name With Allocator
    /// An empty set whose table will come from `allocator`. Nothing is
    /// allocated until the first insert.
    ///
    /// # Examples
    ///
    /// ```
    /// var arena = ArenaAllocator();
    /// var s = Set[Int64, DefaultHasher, ArenaAllocator](allocator: arena);
    /// s.insert(1);  // allocated from the arena
    /// ```
    public init(allocator allocator: A) {
        self.dict = Dictionary[T, Unit, H, A](allocator: allocator);
    }

    /// @name With Capacity And Allocator
    /// An empty set with room for at least `capacity` elements before
    /// growing, allocated from `allocator`.
    public init(capacity capacity: Int64, allocator allocator: A) {
        self.dict = Dictionary[T, Unit, H, A](capacity: capacity, allocator: allocator);
    }

    /// The allocator this set's table comes from.
    public var allocator: A { self.dict.allocator }

    // ========================================================================
    // PROPERTIES
    // ========================================================================

    /// Number of unique elements; O(1).
    ///
    /// Forwards to the backing dictionary's `count`.
    ///
    /// # Examples
    ///
    /// ```
    /// Set(from: [1, 2, 3]).count;   // 3
    /// Set[Int64]().count;     // 0
    /// ```
    public var count: Int64 {
        get { self.dict.count }
    }

    /// Total bucket capacity in the backing dictionary — always
    /// `>= count`.
    ///
    /// Resizes (via the dictionary's 75% load policy) trigger the
    /// next insert past the threshold. Use `reserveCapacity(...)` to
    /// pre-grow and `shrinkToFit()` to release excess.
    ///
    /// # Examples
    ///
    /// ```
    /// let s = Set[String](capacity: 100);
    /// s.capacity;  // 128
    /// ```
    public var capacity: Int64 {
        get { self.dict.capacity }
    }

    /// `true` when the set has no elements; equivalent to
    /// `count == 0`.
    ///
    /// # Examples
    ///
    /// ```
    /// Set[Int64]().isEmpty;   // true
    /// Set(from: [1]).isEmpty;       // false
    /// ```
    public var isEmpty: Bool {
        get { self.dict.isEmpty }
    }

    // ========================================================================
    // MEMBERSHIP
    // ========================================================================

    /// `true` if `element` is a member of the set; O(1) average.
    ///
    /// Forwards to the dictionary's key lookup. For predicate-based
    /// search use `contains { ... }`.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: Set[Int64] = [1, 2, 3];
    /// s.contains(2);  // true
    /// s.contains(5);  // false
    /// ```
    public func contains(element: T) -> Bool {
        self.dict.contains(element)
    }

    /// Returns a single-pass `SetIterator[T, H, A]` over the elements.
    ///
    /// Order is unspecified and may change between mutations. The
    /// iterator borrows the underlying buffer; do not mutate the
    /// set while iterating.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: Set[Int64] = [1, 2, 3];
    /// for item in s.iter() { print(item); }
    /// let arr = Array(from: s);
    /// ```
    public func iter() -> SetIterator[T, H, A] {
        SetIterator(dictIter: self.dict.iter())
    }

    // ========================================================================
    // ADDING ELEMENTS
    // ========================================================================

    /// Inserts `element`, returning whether it was newly added.
    ///
    /// Returns `true` if the element was added, `false` if it was
    /// already present (in which case the set is unchanged). May
    /// trigger a dictionary resize and COW. For bulk inserts, see
    /// `insert(contentsOf:)`.
    ///
    /// # Examples
    ///
    /// ```
    /// var s: Set[Int64] = [1, 2];
    /// s.insert(3);  // true; s == {1, 2, 3}
    /// s.insert(2);  // false; already present
    /// ```
    public mutating func insert(element: T) -> Bool {
        let oldValue = self.dict.insert(element, Unit());
        oldValue.isNone
    }

    // TODO: public mutating func update(element: T) -> Optional[T]
    //
    // Swift-style replacement insert: returns the previously stored equal
    // element (or .None if newly inserted). Useful when T's equality is
    // custom (e.g. interning, case-insensitive strings) and the caller
    // wants the prior representative back.
    //
    // Blocked on a Dictionary primitive: the current
    // `Dictionary.insert(key:, value:)` overwrites the bucket with the
    // *new* key and only returns the prior `V`, dropping the prior `K`.
    // Add `Dictionary.insertReplacingEntry(key:, value:) -> Optional[(K, V)]`
    // (or similar) first, then this method becomes a one-liner.

    /// Inserts every element produced by an iterable; duplicates
    /// collapse silently.
    ///
    /// Sugar for "insert in a loop". For union with another `Set`,
    /// prefer `formUnion(...)` — it's the same semantically but
    /// reads more naturally.
    ///
    /// # Examples
    ///
    /// ```
    /// var s: Set[Int64] = [1, 2];
    /// s.insert(contentsOf: [3, 4, 5]);  // {1, 2, 3, 4, 5}
    /// s.insert(contentsOf: 5..<8);      // {1, 2, 3, 4, 5, 6, 7}
    /// ```
    public mutating func insert[I](contentsOf elements: I) where I: Iterable, I: not Static, I.Item = T {
        var iter = elements.iter();
        while let .Some(elem) = iter.next() {
            self.insert(elem);
        }
    }

    /// In-place union: adds every element of `other` to `self`.
    ///
    /// Mutating mirror of `union(...)`. For multi-source unions,
    /// chain calls or use `insert(contentsOf:)` over the elements.
    ///
    /// # Examples
    ///
    /// ```
    /// var a: Set[Int64] = [1, 2];
    /// let b: Set[Int64] = [2, 3];
    /// a.formUnion(b);  // a == {1, 2, 3}
    /// ```
    public mutating func formUnion(other: Set[T, H, A]) {
        var otherIter = other.iter();
        while let .Some(elem) = otherIter.next() {
            self.insert(elem);
        }
    }

    // ========================================================================
    // REMOVING ELEMENTS
    // ========================================================================

    /// Removes `element` if present and returns the *stored* element,
    /// or `None` if it was absent.
    ///
    /// Returning the stored value (rather than a `Bool`) matters when
    /// equality is coarser than identity — e.g. case-insensitive keys —
    /// because the set's copy may differ from the probe you passed in.
    /// Leaves a tombstone in the backing dictionary — see
    /// `Dictionary.remove`. Tombstones are reclaimed by the next
    /// resize. Triggers COW only when an element is actually removed.
    ///
    /// # Examples
    ///
    /// ```
    /// var s: Set[Int64] = [1, 2, 3];
    /// s.remove(2);  // .Some(2); s == {1, 3}
    /// s.remove(5);  // .None;    s unchanged
    /// ```
    public mutating func remove(element: T) -> T? {
        match self.dict.removeEntry(element) {
            .Some(pair) => .Some(pair.0),
            .None => .None
        }
    }

    /// Removes every element, leaving capacity untouched.
    ///
    /// Forwards to the dictionary's `clear()`. Follow with
    /// `shrinkToFit()` to release the buffer.
    ///
    /// # Examples
    ///
    /// ```
    /// var s: Set[Int64] = [1, 2, 3];
    /// s.clear();      // s == {}
    /// s.capacity;     // unchanged
    /// ```
    public mutating func clear() {
        self.dict.clear()
    }

    /// Keeps only elements for which `predicate` is true.
    ///
    /// Two-pass implementation: collects elements to remove, then
    /// deletes each. Stable in iteration semantics (set is unordered
    /// anyway). Mirror is `removeAll { ... }`.
    ///
    /// # Examples
    ///
    /// ```
    /// var s: Set[Int64] = [1, 2, 3, 4, 5];
    /// s.retain { (x) in x % 2 == 0 };  // {2, 4}
    /// ```
    public mutating func retain(where predicate: some (&T) -> Bool) {
        var toRemove: Array[T] = [];
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            if not predicate(elem) {
                toRemove.append(elem);
            }
        }
        for elem in toRemove {
            self.remove(elem);
        }
    }

    /// Removes every element for which `predicate` is true.
    ///
    /// Inverse of `retain { ... }`. Same two-pass structure.
    ///
    /// # Examples
    ///
    /// ```
    /// var s: Set[Int64] = [1, 2, 3, 4, 5];
    /// s.removeAll { (x) in x % 2 == 0 };  // {1, 3, 5}
    /// ```
    public mutating func removeAll(where predicate: some (&T) -> Bool) {
        var toRemove: Array[T] = [];
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            if predicate(elem) {
                toRemove.append(elem);
            }
        }
        for elem in toRemove {
            self.remove(elem);
        }
    }

    /// In-place intersection: removes every element of `self` that
    /// is **not** in `other`.
    ///
    /// Mutating mirror of `intersection(...)`. Iterates over
    /// `self`, so the cost scales with `self.count`, not
    /// `other.count`.
    ///
    /// # Examples
    ///
    /// ```
    /// var a: Set[Int64] = [1, 2, 3];
    /// let b: Set[Int64] = [2, 3, 4];
    /// a.formIntersection(b);  // a == {2, 3}
    /// ```
    public mutating func formIntersection(other: Set[T, H, A]) {
        var toRemove: Array[T] = [];
        var selfIter = self.iter();
        while let .Some(elem) = selfIter.next() {
            if not other.contains(elem) {
                toRemove.append(elem);
            }
        }
        for elem in toRemove {
            self.remove(elem);
        }
    }

    /// In-place difference: removes every element of `self` that **is**
    /// in `other`.
    ///
    /// Mutating mirror of `difference(...)`. The result is "self
    /// minus other".
    ///
    /// # Examples
    ///
    /// ```
    /// var a: Set[Int64] = [1, 2, 3];
    /// let b: Set[Int64] = [2, 3, 4];
    /// a.formDifference(b);  // a == {1}
    /// ```
    public mutating func formDifference(other: Set[T, H, A]) {
        var toRemove: Array[T] = [];
        var selfIter = self.iter();
        while let .Some(elem) = selfIter.next() {
            if other.contains(elem) {
                toRemove.append(elem);
            }
        }
        for elem in toRemove {
            self.remove(elem);
        }
    }

    /// In-place symmetric difference: keeps elements in exactly one
    /// of `self` or `other`.
    ///
    /// Mutating mirror of `symmetricDifference(...)`. Two passes:
    /// removes shared elements, then inserts elements unique to
    /// `other`.
    ///
    /// # Examples
    ///
    /// ```
    /// var a: Set[Int64] = [1, 2, 3];
    /// let b: Set[Int64] = [2, 3, 4];
    /// a.formSymmetricDifference(b);  // a == {1, 4}
    /// ```
    public mutating func formSymmetricDifference(other: Set[T, H, A]) {
        var toRemove: Array[T] = [];
        var toAdd: Array[T] = [];

        var selfIter = self.iter();
        while let .Some(elem) = selfIter.next() {
            if other.contains(elem) {
                toRemove.append(elem);
            }
        }

        var otherIter = other.iter();
        while let .Some(elem) = otherIter.next() {
            if not self.contains(elem) {
                toAdd.append(elem);
            }
        }

        for elem in toRemove {
            self.remove(elem);
        }
        for elem in toAdd {
            self.insert(elem);
        }
    }

    // ========================================================================
    // SET OPERATIONS (NON-MUTATING)
    // ========================================================================

    /// Returns a new set containing every element from `self` and
    /// `other`.
    ///
    /// Non-mutating mirror of `formUnion(...)`. Internally clones
    /// `self` (cheap COW) and adds `other` into the copy.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Int64] = [1, 2, 3];
    /// let b: Set[Int64] = [3, 4, 5];
    /// a.union(b);  // {1, 2, 3, 4, 5}
    /// ```
    public func union(other: Set[T, H, A]) -> Set[T, H, A] {
        var result = self.clone();
        result.formUnion(other);
        result
    }

    /// Returns a new set containing only elements present in both
    /// `self` and `other`.
    ///
    /// Non-mutating mirror of `formIntersection(...)`. For
    /// efficiency, iterates over `self`; pass the smaller set as the
    /// receiver if it matters.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Int64] = [1, 2, 3];
    /// let b: Set[Int64] = [2, 3, 4];
    /// a.intersection(b);  // {2, 3}
    /// ```
    public func intersection(other: Set[T, H, A]) -> Set[T, H, A] {
        let selfCount = self.count;
        var result = Set[T, H, A](capacity: selfCount, allocator: self.allocator);
        var selfIter = self.iter();
        while let .Some(elem) = selfIter.next() {
            if other.contains(elem) {
                result.insert(elem);
            }
        }
        result
    }

    /// Returns a new set of every element in `self` that is **not**
    /// in `other` — the set difference, "self minus other".
    ///
    /// Non-mutating mirror of `formDifference(...)`. Order of
    /// arguments matters: `a.difference(b)` is generally not equal
    /// to `b.difference(a)`.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Int64] = [1, 2, 3];
    /// let b: Set[Int64] = [2, 3, 4];
    /// a.difference(b);  // {1}
    /// b.difference(a);  // {4}
    /// ```
    public func difference(other: Set[T, H, A]) -> Set[T, H, A] {
        let selfCount = self.count;
        var result = Set[T, H, A](capacity: selfCount, allocator: self.allocator);
        var selfIter = self.iter();
        while let .Some(elem) = selfIter.next() {
            if not other.contains(elem) {
                result.insert(elem);
            }
        }
        result
    }

    /// Returns a new set of elements in exactly one of `self` or
    /// `other`.
    ///
    /// Non-mutating mirror of `formSymmetricDifference(...)`.
    /// Equivalent to `union(...) - intersection(...)`. The
    /// operation is commutative — order of arguments doesn't change
    /// the result.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Int64] = [1, 2, 3];
    /// let b: Set[Int64] = [2, 3, 4];
    /// a.symmetricDifference(b);  // {1, 4}
    /// ```
    public func symmetricDifference(other: Set[T, H, A]) -> Set[T, H, A] {
        let selfCount = self.count;
        let otherCount = other.count;
        var result = Set[T, H, A](capacity: selfCount + otherCount, allocator: self.allocator);

        // Add elements in self but not other
        var selfIter = self.iter();
        while let .Some(elem) = selfIter.next() {
            if not other.contains(elem) {
                result.insert(elem);
            }
        }

        // Add elements in other but not self
        var otherIter = other.iter();
        while let .Some(elem) = otherIter.next() {
            if not self.contains(elem) {
                result.insert(elem);
            }
        }

        result
    }

    // ========================================================================
    // SET RELATIONS
    // ========================================================================

    /// `true` if every element of `self` appears in `other`.
    ///
    /// A set is always a subset of itself (reflexive). Short-circuits
    /// on the first missing element, and skips the inner scan when
    /// `self.count > other.count`. For "subset but not equal" use
    /// `isStrictSubset(of:)`.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Int64] = [1, 2];
    /// let b: Set[Int64] = [1, 2, 3];
    /// a.isSubset(of: b);  // true
    /// b.isSubset(of: a);  // false
    /// a.isSubset(of: a);  // true
    /// ```
    public func isSubset(of other: Set[T, H, A]) -> Bool {
        if self.count > other.count {
            return false
        }
        var selfIter = self.iter();
        while let .Some(elem) = selfIter.next() {
            if not other.contains(elem) {
                return false
            }
        }
        true
    }

    /// `true` if `self` is a subset of `other` and the two sets are
    /// not equal.
    ///
    /// Strict (proper) subset — excludes the case where the sets are
    /// equal. Mirror of `isStrictSuperset(of:)`.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Int64] = [1, 2];
    /// let b: Set[Int64] = [1, 2, 3];
    /// a.isStrictSubset(of: b);  // true
    /// a.isStrictSubset(of: a);  // false (equal, not strict)
    /// ```
    public func isStrictSubset(of other: Set[T, H, A]) -> Bool {
        self.isSubset(of: other) and self.count < other.count
    }

    /// `true` if every element of `other` appears in `self`.
    ///
    /// Reflexive (a set is its own superset). Implemented as
    /// `other.isSubset(of: self)` for code reuse.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Int64] = [1, 2, 3];
    /// let b: Set[Int64] = [1, 2];
    /// a.isSuperset(of: b);  // true
    /// b.isSuperset(of: a);  // false
    /// ```
    public func isSuperset(of other: Set[T, H, A]) -> Bool {
        other.isSubset(of: self)
    }

    /// `true` if `self` is a superset of `other` and the two sets
    /// are not equal.
    ///
    /// Strict (proper) superset. Mirror of `isStrictSubset(of:)`.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Int64] = [1, 2, 3];
    /// let b: Set[Int64] = [1, 2];
    /// a.isStrictSuperset(of: b);  // true
    /// a.isStrictSuperset(of: a);  // false (equal, not strict)
    /// ```
    public func isStrictSuperset(of other: Set[T, H, A]) -> Bool {
        self.isSuperset(of: other) and self.count > other.count
    }

    /// `true` if `self` and `other` share no elements.
    ///
    /// Iterates over the smaller set for efficiency (swaps the
    /// arguments internally if needed). Empty sets are disjoint
    /// from anything, including each other.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Int64] = [1, 2];
    /// let b: Set[Int64] = [3, 4];
    /// let c: Set[Int64] = [2, 3];
    /// a.isDisjoint(with: b);  // true
    /// a.isDisjoint(with: c);  // false (share 2)
    /// ```
    public func isDisjoint(with other: Set[T, H, A]) -> Bool {
        // Iterate over the smaller set for efficiency
        if self.count > other.count {
            return other.isDisjoint(with: self)
        }
        var selfIter = self.iter();
        while let .Some(elem) = selfIter.next() {
            if other.contains(elem) {
                return false
            }
        }
        true
    }

    // ========================================================================
    // SEARCHING AND PREDICATES
    // ========================================================================

    /// `true` if any element satisfies `predicate`.
    ///
    /// Linear scan; short-circuits on the first match. `false` for
    /// empty sets. The aliased shape `any { ... }` exists for
    /// symmetry with `Array`.
    ///
    /// # Examples
    ///
    /// ```
    /// Set(from: [1, 2, 3]).contains(where: { (x) in x > 2 });  // true
    /// Set(from: [1, 2, 3]).contains(where: { (x) in x > 5 });  // false
    /// ```
    public func contains(where predicate: some (&T) -> Bool) -> Bool {
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            if predicate(elem) {
                return true
            }
        }
        false
    }

    /// Lends *some* element matching `predicate`, or `None`.
    ///
    /// "First" is determined by iteration order, which is
    /// unspecified — treat the result as arbitrary among matching
    /// elements. Short-circuits on the first match.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: Set[Int64] = [1, 2, 3, 4, 5];
    /// s.find { (x) in x > 3 };   // Some(4) or Some(5)
    /// s.find { (x) in x > 99 };  // None
    /// ```
    public func find(where predicate: some (&T) -> Bool) -> Optional[&T] {
        for slot in 0..<self.dict.slotCount {
            if let .Some(elem) = self.dict.keyAt(slot) {
                if predicate(elem) { return self.dict.keyAt(slot); }
            }
        }
        .None
    }

    /// `true` when every element satisfies `predicate` (vacuously
    /// true for empty sets).
    ///
    /// Short-circuits on the first failure. Dual of
    /// `any { ... }`.
    ///
    /// # Examples
    ///
    /// ```
    /// Set(from: [2, 4, 6]).all { (x) in x % 2 == 0 };  // true
    /// Set(from: [1, 2, 4]).all { (x) in x % 2 == 0 };  // false
    /// Set[Int64]().all { (x) in false };           // true (vacuous)
    /// ```
    public func all(where predicate: some (&T) -> Bool) -> Bool {
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            if not predicate(elem) {
                return false
            }
        }
        true
    }

    /// `true` when at least one element satisfies `predicate`.
    ///
    /// Alias for `contains { ... }` — both names exist so
    /// predicate-style code reads naturally regardless of context.
    /// Short-circuits.
    ///
    /// # Examples
    ///
    /// ```
    /// Set(from: [1, 2, 3]).any { (x) in x > 2 };  // true
    /// Set[Int64]().any { (x) in true };     // false (empty)
    /// ```
    public func any(where predicate: some (&T) -> Bool) -> Bool {
        self.contains(where: predicate)
    }

    /// Returns the number of elements for which `predicate` is true.
    ///
    /// Linear scan, no short-circuit. For just a presence check use
    /// `any { ... }`; for a yes/no on every element,
    /// `all { ... }`.
    ///
    /// # Examples
    ///
    /// ```
    /// Set(from: [1, 2, 3, 4, 5]).countItems { (x) in x % 2 == 0 };  // 2
    /// Set[Int64]().countItems { (x) in true };                // 0
    /// ```
    public func countItems(where predicate: some (&T) -> Bool) -> Int64 {
        var count: Int64 = 0;
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            if predicate(elem) {
                count = count + 1;
            }
        }
        count
    }

    // ========================================================================
    // TRANSFORMATIONS
    // ========================================================================

    /// Returns a new set containing only elements for which
    /// `predicate` is true.
    ///
    /// Non-mutating mirror of `retain { ... }`. Allocates a fresh
    /// set; for in-place filtering use `retain` or
    /// `removeAll { ... }`.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: Set[Int64] = [1, 2, 3, 4, 5];
    /// let evens = s.filter { (x) in x % 2 == 0 };  // {2, 4}
    /// ```
    public func filter(where predicate: some (&T) -> Bool) -> Set[T, H, A] {
        var result = Set[T, H, A](allocator: self.allocator);
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            if predicate(elem) {
                result.insert(elem);
            }
        }
        result
    }

    /// Returns a new set with each element run through `transform`.
    ///
    /// **Cardinality may shrink**: if `transform` maps two distinct
    /// elements to the same output, the result holds only one copy
    /// (sets are unique). For an `Optional`-aware variant that drops
    /// `None`, use `compactMap(...)`.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: Set[Int64] = [1, 2, 3];
    /// let doubled = s.map { (x) in x * 2 };
    /// // {2, 4, 6}
    ///
    /// let words: Set[String] = ["Hello", "WORLD"];
    /// let lower = words.map { (w) in w.lowercased() };
    /// // {"hello", "world"} — even though both originals lowercase to distinct strings
    /// ```
    public func map[U](transform: (T) -> U) -> Set[U, H] where U: Hashable {
        var result = Set[U, H]();
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            let transformed = transform(elem);
            result.insert(transformed);
        }
        result
    }

    /// Returns a new set with each element run through `transform`,
    /// dropping any `None` results.
    ///
    /// Useful for parse-or-skip patterns. Same uniqueness caveat as
    /// `map(...)` — collisions in the transformed values
    /// collapse.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: Set[String] = ["1", "two", "3"];
    /// let nums = s.compactMap { (t) in Int64(parsing: t) };
    /// // {1, 3}  — "two" failed to parse
    /// ```
    public func compactMap[U](transform: (T) -> U?) -> Set[U, H] where U: Hashable {
        var result = Set[U, H]();
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            if let .Some(transformed) = transform(elem) {
                result.insert(transformed);
            }
        }
        result
    }

    /// Returns a new set formed by unioning every set produced by
    /// `transform`.
    ///
    /// Each element maps to a `Set[U, H]`; those sets are merged
    /// together. The result holds the unique union — duplicates
    /// across sub-sets collapse, as with all set operations.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: Set[Int64] = [1, 2];
    /// let expanded = s.flatMap { (x) in Set(from: [x, x * 10]) };
    /// // {1, 10, 2, 20}
    /// ```
    public func flatMap[U](transform: (T) -> Set[U, H]) -> Set[U, H] where U: Hashable {
        var result = Set[U, H]();
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            let transformedSet = transform(elem);
            result.formUnion(transformedSet);
        }
        result
    }

    // ========================================================================
    // CAPACITY MANAGEMENT
    // ========================================================================

    /// Grows the backing dictionary so at least `minimumCapacity`
    /// elements fit without resizing.
    ///
    /// No-op when current capacity already suffices. Implemented by
    /// rebuilding the underlying dictionary at the new capacity (a
    /// little heavier than `Dictionary.reserveCapacity` directly,
    /// since it reinserts each element). Opposite of `shrinkToFit()`.
    ///
    /// # Examples
    ///
    /// ```
    /// var s = Set[String]();
    /// s.reserveCapacity(1000);
    /// // No reallocations for the first ~750 inserts.
    /// ```
    public mutating func reserveCapacity(minimumCapacity: Int64) {
        if self.capacity < minimumCapacity {
            // Create new dictionary with required capacity
            var newDict = Dictionary[T, Unit, H, A](capacity: minimumCapacity, allocator: self.allocator);
            var iter = self.iter();
            while let .Some(elem) = iter.next() {
                newDict.insert(elem, Unit());
            }
            self.dict = newDict;
        }
    }

    /// Reduces backing-dictionary capacity to fit the current count.
    ///
    /// Rebuilds the dictionary at a smaller capacity, dropping any
    /// tombstones. No-op when capacity already matches. Useful after
    /// large removals.
    ///
    /// # Examples
    ///
    /// ```
    /// var s = Set[String](capacity: 1000);
    /// s.insert("a");
    /// s.shrinkToFit();  // capacity drops toward count
    /// ```
    public mutating func shrinkToFit() {
        if self.capacity > self.count {
            var newDict = Dictionary[T, Unit, H, A](capacity: self.count, allocator: self.allocator);
            var iter = self.iter();
            while let .Some(elem) = iter.next() {
                newDict.insert(elem, Unit());
            }
            self.dict = newDict;
        }
    }

    // ========================================================================
    // CONVERSIONS
    // ========================================================================

    /// Returns an `Array[T]` with every element of the set.
    ///
    /// Order matches iteration order (i.e. unspecified). Capacity is
    /// pre-reserved to `count` so the build avoids reallocations.
    /// For an ordering, follow with `Array.sort()` or
    /// `sorted()` (in the `T: Comparable` extension below).
    ///
    /// # Examples
    ///
    /// ```
    /// let s: Set[Int64] = [1, 2, 3];
    /// let arr = s.toArray();  // [1, 2, 3] in some order
    /// ```
    public func toArray() -> Array[T] {
        var result = Array[T]();
        result.reserveCapacity(self.count);
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            result.append(elem);
        }
        result
    }

    // ========================================================================
    // PRIVATE HELPERS
    // ========================================================================

    /// @name From Dict
    /// Wraps an existing backing `Dictionary` in a new `Set`. Used by
    /// `clone()` and other helpers.
    private init(dict dict: Dictionary[T, Unit, H, A]) {
        self.dict = dict;
    }

    /// Returns the backing `Dictionary[T, Unit, H, A]`. Internal helper
    /// for extensions that need direct dictionary access.
    func getDict() -> Dictionary[T, Unit, H, A] { self.dict }

    /// Returns a `Set` sharing the same storage; the deep copy is
    /// deferred until either side mutates.
    ///
    /// O(1) — bumps the backing dictionary's `RcBox` refcount. The
    /// first mutation on either side triggers the deep clone. For
    /// an immediate eager copy, use `deepClone()` (in the
    /// `T: Cloneable` extension below).
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Int64] = [1, 2, 3];
    /// var b = a.clone();   // O(1), shares storage
    /// b.insert(4);         // b deep-copies here; a is unchanged
    /// ```
    public func clone() -> Set[T, H, A] {
        Set(dict: self.dict.clone())
    }
}

// Constructors that make their own allocator.
extend Set[T, H, A] where A: Defaultable {
    /// @name Empty
    /// Creates an empty set with no allocation.
    ///
    /// The first insert allocates the smallest dictionary bucket
    /// array (currently 8 slots). For pre-sized creation, use
    /// `init(capacity:)`.
    ///
    /// # Examples
    ///
    /// ```
    /// let s = Set[String]();
    /// s.isEmpty;   // true
    /// s.capacity;  // 0
    /// ```
    public init() {
        self.init(allocator: A());
    }

    /// @name With Capacity
    /// Creates an empty set sized to hold at least `capacity` elements
    /// without resizing.
    ///
    /// The actual allocated capacity rounds up to the next power of
    /// two (minimum 8) per the underlying dictionary policy. A
    /// non-positive `capacity` behaves like `init()`. Panics on
    /// allocation failure.
    ///
    /// # Examples
    ///
    /// ```
    /// var s = Set[String](capacity: 1000);
    /// s.capacity;  // 1024
    /// s.count;     // 0
    /// ```
    public init(capacity capacity: Int64) {
        self.init(capacity: capacity, allocator: A());
    }

    /// @name From Iterable
    /// Creates a set by inserting every element produced by an
    /// iterable.
    ///
    /// Duplicates collapse silently (insert returns `false` for the
    /// already-present case). Capacity grows geometrically as
    /// inserts arrive — for sized sources, follow up with
    /// `shrinkToFit()` if memory matters.
    ///
    /// # Examples
    ///
    /// ```
    /// let arr = [1, 2, 2, 3, 3, 3];
    /// let s = Set(from: arr);    // {1, 2, 3}
    /// let r   = Set(from: 1..<4);  // {1, 2, 3}
    /// ```
    public init[I](from elements: I) where I: Iterable, I: not Static, I.Item = T {
        self.init(allocator: A());
        var iter = elements.iter();
        while let .Some(elem) = iter.next() {
            self.insert(elem);
        }
    }

    /// @name Array Literal
    /// Creates a set from an array literal slice — emitted by the
    /// compiler when you write `let s: Set[Int64] = [1, 2, 3]`.
    ///
    /// Pre-allocates capacity to the literal's element count (so the
    /// build avoids resizing) and inserts each element. Duplicates
    /// collapse.
    ///
    /// # Examples
    ///
    /// ```
    /// // Triggered by the array-literal-with-Set-annotation syntax:
    /// let nums: Set[Int64] = [1, 2, 3];
    /// ```
    public init(arrayLiteral elements: LiteralSlice[T]) {
        self.init(capacity: elements.count, allocator: A());
        var iter = elements.iter();
        while let .Some(elem) = iter.next() {
            self.insert(elem);
        }
    }
}

// ============================================================================
// CONDITIONAL EXTENSIONS - EQUATABLE
// ============================================================================

/// `Equatable` conformance — every `Set[T, H, A]` is equatable because
/// `T: Hashable` already implies `T: Equatable`.
extend Set[T, H, A]: Equatable where T: Hashable, H: Hasher, H: Defaultable {
    /// `true` when `self` and `other` contain exactly the same
    /// elements.
    ///
    /// Order-independent (sets are unordered). Implemented as
    /// "equal counts and `self.isSubset(of: other)`" — short-circuits
    /// at the count check.
    ///
    /// # Examples
    ///
    /// ```
    /// Set(from: [1, 2, 3]).isEqual(to: Set(from: [3, 2, 1]));  // true
    /// Set(from: [1, 2]).isEqual(to: Set(from: [1, 2, 3]));     // false
    /// ```
    public func isEqual(to other: Set[T, H, A]) -> Bool {
        if self.count != other.count {
            return false
        }
        self.isSubset(of: other)
    }
}

// ============================================================================
// CONDITIONAL EXTENSIONS - HASHABLE
// ============================================================================

/// `Hashable` conformance — order-independent, so two sets with the
/// same elements hash equal regardless of insertion order.
extend Set[T, H, A]: Hashable where T: Hashable, H: Hasher, H: Defaultable {
    /// Order-independent hash: hashes each element with a fresh hasher
    /// and combines the per-element digests with a commutative
    /// (wrapping) sum, then feeds the count and combined sum into
    /// `hasher`.
    ///
    /// Consistent with `Equatable`: equal sets (same elements, any
    /// insertion order) produce equal hashes.
    ///
    /// # Examples
    ///
    /// ```
    /// var h = DefaultHasher();
    /// let s: Set[Int64] = [1, 2, 3];
    /// s.hash(into: h);   // same digest as for a s built as [3, 2, 1]
    /// ```
    public func hash[H2](mutating into hasher: H2) where H2: Hasher {
        var combined: UInt64 = 0;
        var elems = self.iter();
        while let .Some(elem) = elems.next() {
            var elemHasher = H();
            elem.hash(into: elemHasher);
            // Wrapping addition is a safe commutative combiner.
            combined = combined.addWrapping(elemHasher.finish());
        }
        self.count.hash(into: hasher);
        combined.hash(into: hasher);
    }
}

// ============================================================================
// CONDITIONAL EXTENSIONS - FORMATTABLE
// ============================================================================

/// `Formattable` conformance — renders a set as `"{e1, e2, e3}"` when
/// its elements are themselves `Formattable`.
///
/// Drives string interpolation. Empty sets render as `"{}"`. Element
/// order in the output matches iteration order and is unspecified.
extend Set[T, H, A]: Formattable where T: Formattable, T: Hashable, H: Hasher, H: Defaultable {
    /// Renders the set as `"{" + elements.joined(by: ", ") + "}"`,
    /// passing `options` to each element's `format`.
    ///
    /// # Examples
    ///
    /// ```
    /// Set[Int64]().formatted();    // "{}"
    /// "\(Set(from: [1, 2, 3]))";      // "{1, 2, 3}" via interpolation
    /// ```
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(char: '{');
        var first = true;
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            if not first {
                writer.append(", ")
            }
            first = false;
            elem.format(into: writer, options)
        }
        writer.append(char: '}')
    }
}

// ============================================================================
// CONDITIONAL EXTENSIONS - CLONEABLE
// ============================================================================

/// Eager-copy variant of `clone()` for callers that don't want to
/// inherit the COW share with the source. Available when `T` itself
/// is `Cloneable`.
extend Set[T, H, A] where T: Hashable, T: Cloneable, H: Hasher, H: Defaultable {
    /// Returns a fully-detached copy of the set with no shared
    /// storage; every element is also `clone()`-d.
    ///
    /// Use over `clone()` when you specifically want to break the
    /// lazy COW share — for example, before passing the copy to
    /// another thread or system that might race with further
    /// mutations.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: Set[Array[Int64]] = [[1, 2], [3, 4]];  // Set of arrays
    /// let b = a.deepClone();          // fully independent copy
    /// ```
    public func deepClone() -> Set[T, H, A] {
        var result = Set[T, H, A](capacity: self.count, allocator: self.allocator);
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            result.insert(elem.clone());
        }
        result
    }
}

// ============================================================================
// CONDITIONAL EXTENSIONS - COMPARABLE
// ============================================================================

/// Ordering-aware operations available when `T: Comparable`.
extend Set[T, H, A] where T: Hashable, T: Comparable, H: Hasher, H: Defaultable {
    /// Lends the smallest element, or `None` for an empty set.
    ///
    /// Single linear pass; ties go to the first occurrence in
    /// iteration order (which is unspecified, so equally-minimal
    /// elements compare equal anyway).
    ///
    /// # Examples
    ///
    /// ```
    /// Set(from: [3, 1, 4]).min();  // Some(1)
    /// Set[Int64]().min();    // None
    /// ```
    public func min() -> Optional[&T] {
        self.dict.keyAt(self.bestSlot({ (a, b) in a.compare(b) == Ordering.Less }))
    }

    /// Lends the largest element, or `None` for an empty set.
    ///
    /// Single linear pass. Mirror of `min()`.
    ///
    /// # Examples
    ///
    /// ```
    /// Set(from: [3, 1, 4]).max();  // Some(4)
    /// Set[Int64]().max();    // None
    /// ```
    public func max() -> Optional[&T] {
        self.dict.keyAt(self.bestSlot({ (a, b) in a.compare(b) == Ordering.Greater }))
    }

    /// The slot of the element that `better` prefers over every other
    /// (first occurrence on ties), or `-1` for an empty set.
    private func bestSlot(better: some (&T, &T) -> Bool) -> Int64 {
        var best = -1;
        for slot in 0..<self.dict.slotCount {
            if let .Some(elem) = self.dict.keyAt(slot) {
                if best < 0 {
                    best = slot;
                } else if let .Some(current) = self.dict.keyAt(best) {
                    if better(elem, current) { best = slot; }
                }
            }
        }
        best
    }

    /// Returns the set's elements as an ascending-sorted `Array[T]`.
    ///
    /// Convenience for "I want this set as an ordered list". Duplicates
    /// have already collapsed in the set, so the result has no repeats.
    ///
    /// # Examples
    ///
    /// ```
    /// Set(from: [3, 1, 4, 1, 5]).sorted();  // [1, 3, 4, 5]
    /// ```
    public func sorted() -> Array[T] {
        var arr = self.toArray();
        arr.sort();
        arr
    }
}

// ============================================================================
// CONDITIONAL EXTENSIONS - NUMERIC
// ============================================================================

/// Aggregation available when `T` forms an `Addable` monoid (`T + T = T`
/// with a `Defaultable` zero).
extend Set[T, H, A] where T: Hashable, T: Addable, T.Output = T, T: Defaultable, H: Hasher, H: Defaultable {
    /// Returns the sum of every element, starting from `T()` (the
    /// default-constructed zero).
    ///
    /// Empty sets return `T()` — `0` for `Int64`, `""` for `String`,
    /// etc. Linear in `count`.
    ///
    /// # Examples
    ///
    /// ```
    /// Set(from: [1, 2, 3]).sum();  // 6
    /// Set[Int64]().sum();    // 0
    /// ```
    public func sum() -> T {
        var total = T();
        var iter = self.iter();
        while let .Some(elem) = iter.next() {
            total = total.add(elem);
        }
        total
    }
}

// ============================================================================
// DIRECT ITERABLE CONFORMANCE
// ============================================================================

// TODO: DirectIterable protocol not yet implemented
// /// DirectIterable conformance allows using iterator methods directly on sets.
// extend Set[T, H, A]: DirectIterable[T] where T: Hashable, H: Hasher, H: Defaultable {
//     public static func collect[I](from iter: I) -> Set[T, H, A] where I: Iterator, I.Item = T {
//         var result = Set[T, H, A]();
//         var iterator = iter;
//         while let .Some(elem) = iterator.next() {
//              result.insert( elem);
//         }
//         result
//     }
// }

// ============================================================================
// EXPRESSIBLE BY ARRAY LITERAL
// ============================================================================

/// `ExpressibleByArrayLiteral` conformance — what makes
/// `let s: Set = [1, 2, 3]` compile. The array-literal syntax is
/// shared with `Array`; the set form is selected by the type
/// annotation.
///
/// # Examples
///
/// ```
/// let numbers: Set[Int64] = [1, 2, 3];
/// let strings: Set[String] = ["a", "b", "c"];
/// let empty: Set[Int64] = [];
/// ```
extend Set[T, H, A]: ExpressibleByArrayLiteral where T: Hashable, H: Hasher, H: Defaultable, A: Defaultable {
    /// `ExpressibleByArrayLiteral` element type — equals `T`.
    type Element = T

    /// @name Literal Bridge
    /// Compiler-emitted bridge for `[a, b, c]` literals constructing
    /// a `Set`.
    ///
    /// Forwards to `init(arrayLiteral:)` after wrapping the raw
    /// `(ptr, count)` in a `LiteralSlice`. Not called by user code.
    ///
    /// # Safety
    ///
    /// The compiler guarantees `_arrayLiteralPointer` covers exactly
    /// `_arrayLiteralCount` initialized elements of `T`.
    public init(consuming _arrayLiteralPointer _arrayLiteralPointer: lang.ptr[T], consuming _arrayLiteralCount _arrayLiteralCount: lang.i64) {
        // Release the literal's originals: the slice clones what it reads.
        let elements = LiteralSlice(pointer: _arrayLiteralPointer, count: _arrayLiteralCount);
        self.init(arrayLiteral: elements);
        unsafe elements.dropElements()
    }
}
