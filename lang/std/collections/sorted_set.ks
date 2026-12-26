// SortedSet[T] - B-tree set that iterates in ascending order

module std.collections

import std.core.(Bool, Equatable, Cloneable, Comparable)
import std.text.(Formattable, Formatter, FormatOptions)
import std.numeric.(Int64)
import std.result.(Optional)
import std.memory.(LiteralSlice)
import std.iter.(Iterator, Iterable)
import std.core.(ExpressibleByArrayLiteral)
import std.collections.(Array, SortedDictionary, SortedDictionaryIterator)

// ============================================================================
// ITERATOR
// ============================================================================

/// Iterator over a `SortedSet`'s elements in ascending order.
///
/// Wraps the backing `SortedDictionary`'s iterator and drops the unit
/// value, so it shares that iterator's copy-on-write snapshot behavior.
public struct SortedSetIterator[T]: Iterator {
    type Item = T

    var inner: SortedDictionaryIterator[T, Unit]

    init(inner inner: SortedDictionaryIterator[T, Unit]) {
        self.inner = inner;
    }

    /// Returns the next element in ascending order, or `null` at the end.
    public mutating func next() -> T? {
        guard let .Some(entry) = self.inner.next() else { return .None; }
        .Some(entry.0)
    }
}

// ============================================================================
// SORTED SET
// ============================================================================

/// A set that keeps its elements sorted.
///
/// Iteration and formatting follow ascending order. Because elements
/// are ordered you can ask for the smallest and largest, the nearest
/// element at or around a probe, and every element within a range.
/// Elements only need to be `Comparable`, not `Hashable`.
///
/// # Examples
///
/// ```
/// var s: SortedSet[Int64] = [30, 10, 20];
/// s.insert(15);
/// s.toArray();                        // [10, 15, 20, 30]
/// s.first;                            // Some(10)
/// s.element(atOrAfter: 16);           // Some(20)
/// s.elements(from: 12, upTo: 30);     // [15, 20]
/// ```
///
/// # Representation
///
/// A `SortedDictionary[T, Unit]`, the same way `Set` wraps
/// `Dictionary`. All the B-tree logic lives in `SortedDictionary`.
///
/// # Guarantees
///
/// - `contains`, `insert` and `remove` are O(log n).
/// - `first`, `last`, `element(atOrAfter:)` and `element(atOrBefore:)`
///   are O(log n).
/// - Union, intersection and difference are O(n + m) merges plus
///   O(log) inserts for the result.
/// - Copies share storage until one side is mutated.
public struct SortedSet[T]: Iterable, Cloneable where T: Comparable {
    /// `Iterable` element type.
    type Item = T
    /// Iterator type returned by `iter()`.
    type TargetIterator = SortedSetIterator[T]

    /// The backing tree; values are the zero-size `Unit`.
    var storage: SortedDictionary[T, Unit]

    // ========================================================================
    // CONSTRUCTORS
    // ========================================================================

    /// @name Empty
    /// Creates an empty sorted set with no allocation.
    ///
    /// # Examples
    ///
    /// ```
    /// let s = SortedSet[Int64]();
    /// s.count;  // 0
    /// ```
    public init() {
        self.storage = SortedDictionary[T, Unit]();
    }

    /// @name From Elements
    /// Creates a sorted set from the elements an iterable produces.
    /// Duplicates are dropped.
    ///
    /// # Examples
    ///
    /// ```
    /// let s = SortedSet(from: [3, 1, 3, 2]);
    /// s.toArray();  // [1, 2, 3]
    /// ```
    public init[I](from elements: I) where I: Iterable, I: not Static, I.Item = T {
        self.init();
        var iter = elements.iter();
        while let .Some(element) = iter.next() {
            self.insert(element);
        }
    }

    /// @name From Storage
    /// Wraps an existing tree. Internal.
    init(storage storage: SortedDictionary[T, Unit]) {
        self.storage = storage;
    }

    // ========================================================================
    // PROPERTIES
    // ========================================================================

    /// The number of elements. O(1).
    public var count: Int64 { self.storage.count }

    /// `true` when the set has no elements. O(1).
    public var isEmpty: Bool { self.storage.isEmpty }

    /// The smallest element, or `null` when empty. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let s: SortedSet[Int64] = [3, 1, 2];
    /// s.first;  // Some(1)
    /// ```
    public var first: T? {
        guard let .Some(entry) = self.storage.first else { return .None; }
        .Some(entry.0)
    }

    /// The largest element, or `null` when empty. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let s: SortedSet[Int64] = [3, 1, 2];
    /// s.last;  // Some(3)
    /// ```
    public var last: T? {
        guard let .Some(entry) = self.storage.last else { return .None; }
        .Some(entry.0)
    }

    // ========================================================================
    // LOOKUP
    // ========================================================================

    /// Returns `true` if `element` is in the set. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let s: SortedSet[Int64] = [1, 2];
    /// s.contains(2);  // true
    /// ```
    public func contains(element: T) -> Bool {
        self.storage.contains(element)
    }

    /// Returns the smallest element `>= element`, or `null` when every
    /// element is smaller. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let s: SortedSet[Int64] = [10, 20];
    /// s.element(atOrAfter: 15);  // Some(20)
    /// ```
    public func element(atOrAfter element: T) -> T? {
        guard let .Some(entry) = self.storage.entry(atOrAfter: element) else { return .None; }
        .Some(entry.0)
    }

    /// Returns the largest element `<= element`, or `null` when every
    /// element is larger. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let s: SortedSet[Int64] = [10, 20];
    /// s.element(atOrBefore: 15);  // Some(10)
    /// ```
    public func element(atOrBefore element: T) -> T? {
        guard let .Some(entry) = self.storage.entry(atOrBefore: element) else { return .None; }
        .Some(entry.0)
    }

    /// Returns the elements in `lower..<upper`, ascending. O(log n + k)
    /// for `k` results.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: SortedSet[Int64] = [1, 5, 9];
    /// s.elements(from: 2, upTo: 9);  // [5]
    /// ```
    public func elements(from lower: T, upTo upper: T) -> Array[T] {
        var result = Array[T]();
        var iter = self.iter(from: lower);
        while let .Some(element) = iter.next() {
            if element >= upper { break; }
            result.append(element)
        }
        result
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Inserts `element`, returning `true` if it was not already
    /// present. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// var s = SortedSet[Int64]();
    /// s.insert(1);  // true
    /// s.insert(1);  // false
    /// ```
    public mutating func insert(element: T) -> Bool {
        self.storage.insert(element, Unit()).isNone
    }

    /// Removes `element`, returning it if it was present. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// var s: SortedSet[Int64] = [1, 2];
    /// s.remove(1);  // Some(1)
    /// s.remove(1);  // null
    /// ```
    public mutating func remove(element: T) -> T? {
        guard let .Some(_) = self.storage.remove(element) else { return .None; }
        .Some(element)
    }

    /// Removes and returns the smallest element, or `null` when empty.
    ///
    /// # Examples
    ///
    /// ```
    /// var s: SortedSet[Int64] = [2, 1];
    /// s.popFirst();  // Some(1)
    /// ```
    public mutating func popFirst() -> T? {
        guard let .Some(entry) = self.storage.popFirst() else { return .None; }
        .Some(entry.0)
    }

    /// Removes and returns the largest element, or `null` when empty.
    ///
    /// # Examples
    ///
    /// ```
    /// var s: SortedSet[Int64] = [2, 1];
    /// s.popLast();  // Some(2)
    /// ```
    public mutating func popLast() -> T? {
        guard let .Some(entry) = self.storage.popLast() else { return .None; }
        .Some(entry.0)
    }

    /// Removes every element.
    public mutating func clear() {
        self.storage.clear();
    }

    // ========================================================================
    // SET ALGEBRA
    // ========================================================================

    /// Returns the elements in either set.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: SortedSet[Int64] = [1, 2];
    /// let b: SortedSet[Int64] = [2, 3];
    /// a.union(b).toArray();  // [1, 2, 3]
    /// ```
    public func union(other: SortedSet[T]) -> SortedSet[T] {
        var result = self.clone();
        var iter = other.iter();
        while let .Some(element) = iter.next() {
            result.insert(element);
        }
        result
    }

    /// Returns the elements in both sets.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: SortedSet[Int64] = [1, 2];
    /// let b: SortedSet[Int64] = [2, 3];
    /// a.intersection(b).toArray();  // [2]
    /// ```
    public func intersection(other: SortedSet[T]) -> SortedSet[T] {
        var result = SortedSet[T]();
        var iter = self.iter();
        while let .Some(element) = iter.next() {
            if other.contains(element) { result.insert(element); }
        }
        result
    }

    /// Returns the elements of `self` that are not in `other`.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: SortedSet[Int64] = [1, 2];
    /// let b: SortedSet[Int64] = [2, 3];
    /// a.difference(b).toArray();  // [1]
    /// ```
    public func difference(other: SortedSet[T]) -> SortedSet[T] {
        var result = SortedSet[T]();
        var iter = self.iter();
        while let .Some(element) = iter.next() {
            if not other.contains(element) { result.insert(element); }
        }
        result
    }

    /// Returns `true` if every element of `self` is in `other`.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: SortedSet[Int64] = [1];
    /// let b: SortedSet[Int64] = [1, 2];
    /// a.isSubset(of: b);  // true
    /// ```
    public func isSubset(of other: SortedSet[T]) -> Bool {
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

    /// Iterates the elements in ascending order.
    public func iter() -> SortedSetIterator[T] {
        SortedSetIterator(inner: self.storage.iter())
    }

    /// Iterates the elements in ascending order, starting at the
    /// smallest element `>= lower`.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: SortedSet[Int64] = [1, 5, 9];
    /// for x in s.iter(from: 4) { }  // 5, then 9
    /// ```
    public func iter(from lower: T) -> SortedSetIterator[T] {
        SortedSetIterator(inner: self.storage.iter(from: lower))
    }

    /// Returns the elements as an ascending array. O(n).
    ///
    /// # Examples
    ///
    /// ```
    /// let s: SortedSet[Int64] = [3, 1, 2];
    /// s.toArray();  // [1, 2, 3]
    /// ```
    public func toArray() -> Array[T] {
        self.storage.keys
    }

    // ========================================================================
    // CLONEABLE
    // ========================================================================

    /// Returns a copy that shares storage until either side is mutated.
    public func clone() -> SortedSet[T] {
        SortedSet(storage: self.storage.clone())
    }
}

// ============================================================================
// CONDITIONAL CONFORMANCES
// ============================================================================

/// Two sorted sets are equal when they hold the same elements.
extend SortedSet[T]: Equatable where T: Comparable {
    /// Returns `true` if both sets hold the same elements.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: SortedSet[Int64] = [1, 2];
    /// let b: SortedSet[Int64] = [2, 1];
    /// a == b;  // true
    /// ```
    public func isEqual(to other: SortedSet[T]) -> Bool {
        self.storage.isEqual(to: other.storage)
    }
}

/// Formats as `{a, b, c}` in ascending order, matching `Set`.
extend SortedSet[T]: Formattable where T: Comparable, T: Formattable {
    /// Writes `{e1, e2, ...}` in ascending order; `{}` when empty.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: SortedSet[Int64] = [3, 1, 2];
    /// "\(s)";  // "{1, 2, 3}"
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

/// `[a, b, c]` literal syntax, selected by a `SortedSet` annotation.
extend SortedSet[T]: ExpressibleByArrayLiteral where T: Comparable {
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
    /// Creates a sorted set from a literal. Duplicates are dropped.
    ///
    /// # Examples
    ///
    /// ```
    /// let s: SortedSet[Int64] = [3, 1, 3];
    /// s.count;  // 2
    /// ```
    public init(arrayLiteral elements: LiteralSlice[T]) {
        self.init();
        var iter = elements.iter();
        while let .Some(element) = iter.next() {
            self.insert(element);
        }
    }
}
