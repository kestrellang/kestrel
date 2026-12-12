// OrderedSet[T] - hash set that iterates in insertion order

module std.collections

import std.core.(Bool, Equatable, Cloneable, Hashable, Hasher, Defaultable)
import std.text.(Formattable, Formatter, FormatOptions)
import std.numeric.(Int64)
import std.result.(Optional)
import std.memory.(LiteralSlice)
import std.iter.(Iterator, Iterable)
import std.core.(ExpressibleByArrayLiteral)
import std.collections.(Array, ArrayIterator, Set, OrderedDictionary, DefaultHasher)

// ============================================================================
// ITERATOR
// ============================================================================

/// Iterator over an `OrderedSet`'s elements in insertion order.
///
/// Wraps the backing `OrderedDictionary`'s entry iterator and drops the
/// unit value.
public struct OrderedSetIterator[T]: Iterator {
    type Item = T

    var inner: ArrayIterator[(T, Unit)]

    init(inner inner: ArrayIterator[(T, Unit)]) {
        self.inner = inner;
    }

    /// Returns the next element in insertion order, or `null` at the end.
    public mutating func next() -> T? {
        guard let .Some(entry) = self.inner.next() else { return .None; }
        .Some(entry.0)
    }
}

// ============================================================================
// ORDERED SET
// ============================================================================

/// A hash set that remembers the order its elements were first inserted.
///
/// `OrderedSet` has the same O(1) average membership test as `Set`, but
/// iteration, `toArray()` and formatting follow insertion order.
/// Inserting an element that is already present leaves it where it is.
/// Elements can also be addressed by position with `element(at:)` and
/// `index(of:)`, which makes it a de-duplicating `Array` as much as an
/// ordered `Set`.
///
/// # Examples
///
/// ```
/// var tags: OrderedSet[String] = ["b", "a"];
/// tags.insert("c");      // true
/// tags.insert("a");      // false — already present, stays second
/// tags.toArray();        // ["b", "a", "c"]
/// tags.index(of: "c");   // Some(2)
/// ```
///
/// # Representation
///
/// An `OrderedDictionary[T, Unit, H]`, the same way `Set` wraps
/// `Dictionary`. All the ordering logic lives in `OrderedDictionary`.
///
/// # Guarantees
///
/// - `contains`, `index(of:)` and `insert` are O(1) on average.
/// - `remove` and `remove(at:)` are O(n): later elements shift down.
/// - `popLast` is O(1).
/// - Copies share storage until one side is mutated.
public struct OrderedSet[T, H = DefaultHasher]: Iterable, Cloneable where T: Hashable, H: Hasher, H: Defaultable {
    /// `Iterable` element type.
    type Item = T
    /// Iterator type returned by `iter()`.
    type TargetIterator = OrderedSetIterator[T]

    /// The backing map; values are the zero-size `Unit`.
    var storage: OrderedDictionary[T, Unit, H]

    // ========================================================================
    // CONSTRUCTORS
    // ========================================================================

    /// @name Empty
    /// Creates an empty ordered set with no allocation.
    ///
    /// # Examples
    ///
    /// ```
    /// let s = OrderedSet[Int64]();
    /// s.count;  // 0
    /// ```
    public init() {
        self.storage = OrderedDictionary[T, Unit, H]();
    }

    /// @name From Elements
    /// Creates an ordered set from the elements an iterable produces,
    /// keeping the first occurrence of each.
    ///
    /// # Examples
    ///
    /// ```
    /// let s = OrderedSet(from: [3, 1, 3, 2]);
    /// s.toArray();  // [3, 1, 2]
    /// ```
    public init[I](from elements: I) where I: Iterable, I: not Static, I.Item = T {
        self.init();
        var iter = elements.iter();
        while let .Some(element) = iter.next() {
            self.insert(element);
        }
    }

    /// @name From Storage
    /// Wraps an existing map. Internal.
    init(storage storage: OrderedDictionary[T, Unit, H]) {
        self.storage = storage;
    }

    // ========================================================================
    // PROPERTIES
    // ========================================================================

    /// The number of elements. O(1).
    public var count: Int64 { self.storage.count }

    /// `true` when the set has no elements. O(1).
    public var isEmpty: Bool { self.storage.isEmpty }

    /// The first-inserted element, or `null` when empty.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: OrderedSet[Int64] = [3, 1];
    /// s.first;  // Some(3)
    /// ```
    public var first: T? {
        guard let .Some(entry) = self.storage.first else { return .None; }
        .Some(entry.0)
    }

    /// The most recently inserted element, or `null` when empty.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: OrderedSet[Int64] = [3, 1];
    /// s.last;  // Some(1)
    /// ```
    public var last: T? {
        guard let .Some(entry) = self.storage.last else { return .None; }
        .Some(entry.0)
    }

    // ========================================================================
    // LOOKUP
    // ========================================================================

    /// Returns `true` if `element` is in the set. O(1) average.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: OrderedSet[Int64] = [1, 2];
    /// s.contains(2);  // true
    /// ```
    public func contains(element: T) -> Bool {
        self.storage.contains(element)
    }

    /// Returns the position of `element` in insertion order, or `null`
    /// when absent. O(1) average.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: OrderedSet[String] = ["b", "a"];
    /// s.index(of: "a");  // Some(1)
    /// ```
    public func index(of element: T) -> Int64? {
        self.storage.index(of: element)
    }

    /// Returns the element at `index` in insertion order.
    ///
    /// # Errors
    ///
    /// Panics when `index` is outside `0..<count`.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: OrderedSet[String] = ["b", "a"];
    /// s.element(at: 0);  // "b"
    /// ```
    public func element(at index: Int64) -> T {
        self.storage.entry(at: index).0
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Appends `element` if it is not already present, returning `true`
    /// when it was added. An existing element keeps its position.
    /// O(1) average.
    ///
    /// # Examples
    ///
    /// ```
    /// var s = OrderedSet[Int64]();
    /// s.insert(1);  // true
    /// s.insert(1);  // false
    /// ```
    public mutating func insert(element: T) -> Bool {
        if self.storage.contains(element) { return false; }
        self.storage.insert(element, Unit());
        true
    }

    /// Removes `element`, returning it if it was present. Later elements
    /// move up one place; O(n).
    ///
    /// # Examples
    ///
    /// ```
    /// var s: OrderedSet[Int64] = [1, 2, 3];
    /// s.remove(2);    // Some(2)
    /// s.toArray();    // [1, 3]
    /// ```
    public mutating func remove(element: T) -> T? {
        guard let .Some(_) = self.storage.remove(element) else { return .None; }
        .Some(element)
    }

    /// Removes and returns the element at `index`. Later elements move
    /// up one place; O(n).
    ///
    /// # Errors
    ///
    /// Panics when `index` is outside `0..<count`.
    ///
    /// # Examples
    ///
    /// ```
    /// var s: OrderedSet[Int64] = [5, 6];
    /// s.remove(at: 0);  // 5
    /// ```
    public mutating func remove(at index: Int64) -> T {
        self.storage.removeEntry(at: index).0
    }

    /// Removes and returns the most recently inserted element, or `null`
    /// when empty. O(1).
    ///
    /// # Examples
    ///
    /// ```
    /// var s: OrderedSet[Int64] = [5, 6];
    /// s.popLast();  // Some(6)
    /// ```
    public mutating func popLast() -> T? {
        guard let .Some(entry) = self.storage.popLast() else { return .None; }
        .Some(entry.0)
    }

    /// Removes every element.
    public mutating func clear() {
        self.storage.clear();
    }

    /// Keeps only the elements for which `predicate` returns `true`,
    /// preserving their relative order. O(n).
    ///
    /// # Examples
    ///
    /// ```
    /// var s: OrderedSet[Int64] = [4, 1, 2, 3];
    /// s.retain(where: { it % 2 == 0 });
    /// s.toArray();  // [4, 2]
    /// ```
    public mutating func retain(where predicate: (T) -> Bool) {
        self.storage.retain(where: { (element, _) in predicate(element) });
    }

    /// Reorders the elements in place. O(n log n).
    ///
    /// # Examples
    ///
    /// ```
    /// var s: OrderedSet[Int64] = [3, 1, 2];
    /// s.sort(by: { (a, b) in a < b });
    /// s.toArray();  // [1, 2, 3]
    /// ```
    public mutating func sort(by areInIncreasingOrder: (T, T) -> Bool) {
        self.storage.sort(by: { (a, b) in areInIncreasingOrder(a.0, b.0) });
    }

    // ========================================================================
    // SET ALGEBRA
    // ========================================================================

    /// Returns `self`'s elements followed by `other`'s elements that
    /// `self` lacks, each in its own order.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: OrderedSet[Int64] = [2, 1];
    /// let b: OrderedSet[Int64] = [3, 1];
    /// a.union(b).toArray();  // [2, 1, 3]
    /// ```
    public func union(other: OrderedSet[T, H]) -> OrderedSet[T, H] {
        var result = self.clone();
        var iter = other.iter();
        while let .Some(element) = iter.next() {
            result.insert(element);
        }
        result
    }

    /// Returns `self`'s elements that are also in `other`, in `self`'s
    /// order.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: OrderedSet[Int64] = [3, 2, 1];
    /// let b: OrderedSet[Int64] = [1, 3];
    /// a.intersection(b).toArray();  // [3, 1]
    /// ```
    public func intersection(other: OrderedSet[T, H]) -> OrderedSet[T, H] {
        var result = OrderedSet[T, H]();
        var iter = self.iter();
        while let .Some(element) = iter.next() {
            if other.contains(element) { result.insert(element); }
        }
        result
    }

    /// Returns `self`'s elements that are not in `other`, in `self`'s
    /// order.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: OrderedSet[Int64] = [3, 2, 1];
    /// let b: OrderedSet[Int64] = [2];
    /// a.difference(b).toArray();  // [3, 1]
    /// ```
    public func difference(other: OrderedSet[T, H]) -> OrderedSet[T, H] {
        var result = OrderedSet[T, H]();
        var iter = self.iter();
        while let .Some(element) = iter.next() {
            if not other.contains(element) { result.insert(element); }
        }
        result
    }

    /// Returns `true` if every element of `self` is in `other`, ignoring
    /// order.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: OrderedSet[Int64] = [2, 1];
    /// let b: OrderedSet[Int64] = [1, 2, 3];
    /// a.isSubset(of: b);  // true
    /// ```
    public func isSubset(of other: OrderedSet[T, H]) -> Bool {
        if self.count > other.count { return false; }
        var iter = self.iter();
        while let .Some(element) = iter.next() {
            if not other.contains(element) { return false; }
        }
        true
    }

    // ========================================================================
    // ITERATION
    // ========================================================================

    /// Iterates the elements in insertion order.
    public func iter() -> OrderedSetIterator[T] {
        OrderedSetIterator(inner: self.storage.iter())
    }

    /// Returns the elements as an array in insertion order. O(n).
    ///
    /// # Examples
    ///
    /// ```
    /// let s: OrderedSet[Int64] = [3, 1, 2];
    /// s.toArray();  // [3, 1, 2]
    /// ```
    public func toArray() -> Array[T] {
        self.storage.keys
    }

    /// Converts to an unordered `Set` with the same elements.
    public func toSet() -> Set[T, H] {
        Set[T, H](from: self.storage.keys)
    }

    // ========================================================================
    // CLONEABLE
    // ========================================================================

    /// Returns a copy that shares storage until either side is mutated.
    public func clone() -> OrderedSet[T, H] {
        OrderedSet(storage: self.storage.clone())
    }
}

// ============================================================================
// CONDITIONAL CONFORMANCES
// ============================================================================

/// Two ordered sets are equal when they hold the same elements **in the
/// same order**, matching `OrderedDictionary`. Compare `toSet()` results
/// to ignore order.
extend OrderedSet[T, H]: Equatable where T: Hashable, H: Hasher, H: Defaultable {
    /// Returns `true` if both hold equal elements in the same order.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: OrderedSet[Int64] = [1, 2];
    /// let b: OrderedSet[Int64] = [2, 1];
    /// a == b;  // false
    /// ```
    public func isEqual(to other: OrderedSet[T, H]) -> Bool {
        self.storage.isEqual(to: other.storage)
    }
}

/// Formats as `{a, b, c}` in insertion order, matching `Set`.
extend OrderedSet[T, H]: Formattable where T: Hashable, T: Formattable, H: Hasher, H: Defaultable {
    /// Writes `{e1, e2, ...}` in insertion order; `{}` when empty.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: OrderedSet[Int64] = [3, 1, 2];
    /// "\(s)";  // "{3, 1, 2}"
    /// ```
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(char: '{');
        var first = true;
        var iter = self.iter();
        while let .Some(element) = iter.next() {
            if not first {
                writer.append(", ")
            }
            first = false;
            element.format(into: writer, options)
        }
        writer.append(char: '}')
    }
}

/// `[a, b, c]` literal syntax, selected by an `OrderedSet` annotation.
extend OrderedSet[T, H]: ExpressibleByArrayLiteral where T: Hashable, H: Hasher, H: Defaultable {
    /// `ExpressibleByArrayLiteral` element type — equals `T`.
    type Element = T

    /// @name Literal Bridge
    /// Compiler-emitted bridge for `[a, b, c]` literals. Not called by
    /// user code.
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

    /// @name Array Literal
    /// Creates an ordered set from a literal, keeping the first
    /// occurrence of each element.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: OrderedSet[Int64] = [3, 1, 3];
    /// s.toArray();  // [3, 1]
    /// ```
    public init(arrayLiteral elements: LiteralSlice[T]) {
        self.init();
        var iter = elements.iter();
        while let .Some(element) = iter.next() {
            self.insert(element);
        }
    }
}
