// OrderedDictionary[K, V] - hash map that iterates in insertion order

module std.collections

import std.core.(Bool, Equatable, Cloneable, Hashable, Hasher, Defaultable, fatalError)
import std.text.(Formattable, Formatter, FormatOptions)
import std.numeric.(Int64)
import std.result.(Optional)
import std.memory.(LiteralSlice)
import std.iter.(Iterator, Iterable)
import std.collections.(Array, ArrayIterator, Dictionary, DefaultHasher)

// ============================================================================
// ORDERED DICTIONARY
// ============================================================================

/// A hash map that remembers the order its keys were first inserted.
///
/// `OrderedDictionary` has the same O(1) average lookup as `Dictionary`,
/// but iteration, `keys`, `values` and formatting all follow insertion
/// order. Re-inserting an existing key replaces its value in place
/// without moving it. Use it wherever a round trip must keep the order
/// the author wrote: JSON objects, config files, form fields.
///
/// Entries can also be addressed by position with `entry(at:)` and
/// `index(of:)`.
///
/// # Examples
///
/// ```
/// var d: OrderedDictionary[String, Int64] = ["zebra": 1, "apple": 2];
/// d.insert("mango", 3);
/// d.keys;            // ["zebra", "apple", "mango"]
/// d("apple");        // Some(2)
/// d.insert("zebra", 9);
/// d.keys;            // ["zebra", "apple", "mango"] — zebra keeps its slot
/// ```
///
/// # Representation
///
/// Two fields: `entries`, an `Array[(K, V)]` holding the pairs in
/// order, and `positions`, a `Dictionary[K, Int64, H]` mapping each key
/// to its index in `entries`. `entries` is the single source of truth;
/// `positions` is derived from it and kept in sync by every mutation.
///
/// # Guarantees
///
/// - Lookup, `contains`, and inserting a new or existing key are O(1)
///   on average.
/// - `remove` and `removeEntry(at:)` are O(n): later entries shift
///   down one place and their positions are updated.
/// - `popLast` is O(1).
/// - Copies share storage until one side is mutated (both fields are
///   copy-on-write).
public struct OrderedDictionary[K, V, H = DefaultHasher]: Iterable, Cloneable where K: Hashable, H: Hasher, H: Defaultable {
    /// `Iterable` element type — a `(key, value)` tuple.
    type Item = (K, V)
    /// Iterator type returned by `iter()` — walks `entries` in order.
    type TargetIterator = ArrayIterator[(K, V)]

    /// The `(key, value)` pairs in insertion order. Internal rather than
    /// private so the conditional extensions below can read it.
    var entries: Array[(K, V)]
    /// Each key's index in `entries`. Derived from `entries`.
    var positions: Dictionary[K, Int64, H]

    // ========================================================================
    // CONSTRUCTORS
    // ========================================================================

    /// @name Empty
    /// Creates an empty ordered dictionary with no allocation.
    ///
    /// # Examples
    ///
    /// ```
    /// let d = OrderedDictionary[String, Int64]();
    /// d.count;  // 0
    /// ```
    public init() {
        self.entries = Array[(K, V)]();
        self.positions = Dictionary[K, Int64, H]();
    }

    /// @name With Capacity
    /// Creates an empty ordered dictionary with room for at least
    /// `capacity` entries before either backing store grows.
    ///
    /// # Examples
    ///
    /// ```
    /// var d = OrderedDictionary[String, Int64](capacity: 64);
    /// d.count;  // 0
    /// ```
    public init(capacity capacity: Int64) {
        self.entries = Array[(K, V)](capacity: capacity);
        self.positions = Dictionary[K, Int64, H](capacity: capacity);
    }

    /// @name From Pairs
    /// Creates an ordered dictionary from the `(key, value)` pairs an
    /// iterable produces, in the order it produces them.
    ///
    /// A repeated key keeps its first position and takes the last
    /// value.
    ///
    /// # Examples
    ///
    /// ```
    /// let d = OrderedDictionary(from: [("b", 1), ("a", 2), ("b", 3)]);
    /// d.keys;    // ["b", "a"]
    /// d("b");    // Some(3)
    /// ```
    public init[I](from pairs: I) where I: Iterable, I: not Static, I.Item = (K, V) {
        self.init();
        var iter = pairs.iter();
        while let .Some(pair) = iter.next() {
            self.insert(pair.0, pair.1);
        }
    }

    /// @name From Storage
    /// Wraps already-consistent fields. Internal.
    init(entries entries: Array[(K, V)], positions positions: Dictionary[K, Int64, H]) {
        self.entries = entries;
        self.positions = positions;
    }

    // ========================================================================
    // PROPERTIES
    // ========================================================================

    /// The number of entries. O(1).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["a": 1, "b": 2];
    /// d.count;  // 2
    /// ```
    public var count: Int64 { self.entries.count }

    /// `true` when the dictionary has no entries. O(1).
    ///
    /// # Examples
    ///
    /// ```
    /// OrderedDictionary[String, Int64]().isEmpty;  // true
    /// ```
    public var isEmpty: Bool { self.entries.isEmpty }

    /// The keys, in insertion order. Allocates a new array; O(n).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.keys;  // ["b", "a"]
    /// ```
    public var keys: Array[K] {
        var result = Array[K](capacity: self.entries.count);
        for entry in self.entries.iter() {
            result.append(entry.0)
        }
        result
    }

    /// The values, in the insertion order of their keys. Allocates a
    /// new array; O(n).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.values;  // [1, 2]
    /// ```
    public var values: Array[V] {
        var result = Array[V](capacity: self.entries.count);
        for entry in self.entries.iter() {
            result.append(entry.1)
        }
        result
    }

    /// The first-inserted entry, or `null` when empty.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.first;  // Some(("b", 1))
    /// ```
    public var first: (K, V)? {
        if self.entries.isEmpty { return .None; }
        .Some(self.entries(0))
    }

    /// The most recently inserted entry, or `null` when empty.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.last;  // Some(("a", 2))
    /// ```
    public var last: (K, V)? {
        if self.entries.isEmpty { return .None; }
        .Some(self.entries(self.entries.count - 1))
    }

    // ========================================================================
    // SUBSCRIPTS
    // ========================================================================

    /// @name Key
    /// The value stored under `key`, or `null` when absent.
    ///
    /// Assigning `.Some(v)` inserts or replaces (a new key goes at the
    /// end); assigning `.None` removes the key.
    ///
    /// # Examples
    ///
    /// ```
    /// var d: OrderedDictionary[String, Int64] = ["a": 1];
    /// d("a");          // Some(1)
    /// d("z");          // null
    /// d("b") = .Some(2);
    /// d("a") = .None;
    /// d.keys;          // ["b"]
    /// ```
    public subscript(key: K) -> V? {
        get {
            guard let .Some(index) = self.positions(key) else { return .None; }
            .Some(self.entries(index).1)
        }
        set {
            match newValue {
                .Some(value) => { self.insert(key, value); },
                .None => { self.remove(key); }
            }
        }
    }

    /// @name Key With Default
    /// The value stored under `key`, or `defaultValue` when absent.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["a": 1];
    /// d("z", default: 0);  // 0
    /// ```
    public subscript(key: K, default defaultValue: V) -> V {
        get {
            guard let .Some(index) = self.positions(key) else { return defaultValue; }
            self.entries(index).1
        }
    }

    // ========================================================================
    // LOOKUP
    // ========================================================================

    /// Returns `true` if `key` is present. O(1) average.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["a": 1];
    /// d.contains("a");  // true
    /// ```
    public func contains(key: K) -> Bool {
        self.positions.contains(key)
    }

    /// Returns the position of `key` in insertion order, or `null` when
    /// absent. O(1) average.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.index(of: "a");  // Some(1)
    /// ```
    public func index(of key: K) -> Int64? {
        self.positions(key)
    }

    /// Returns the entry at `index` in insertion order.
    ///
    /// # Errors
    ///
    /// Panics when `index` is outside `0..<count`.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.entry(at: 1);  // ("a", 2)
    /// ```
    public func entry(at index: Int64) -> (K, V) {
        self.entries(index)
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Inserts `value` under `key`, returning the value it replaced.
    ///
    /// A new key is appended at the end; an existing key keeps its
    /// position and only its value changes. O(1) average.
    ///
    /// # Examples
    ///
    /// ```
    /// var d = OrderedDictionary[String, Int64]();
    /// d.insert("a", 1);  // null
    /// d.insert("a", 2);  // Some(1)
    /// ```
    public mutating func insert(key: K, value: V) -> V? {
        if let .Some(index) = self.positions(key) {
            let old = self.entries(index).1;
            self.entries(index) = (key, value);
            return .Some(old)
        }
        self.positions.insert(key, self.entries.count);
        self.entries.append((key, value));
        .None
    }

    /// Removes `key`, returning its value, or `null` when absent.
    ///
    /// Later entries move up one place, so this is O(n).
    ///
    /// # Examples
    ///
    /// ```
    /// var d: OrderedDictionary[String, Int64] = ["a": 1, "b": 2];
    /// d.remove("a");  // Some(1)
    /// d.keys;         // ["b"]
    /// ```
    public mutating func remove(key: K) -> V? {
        guard let .Some(index) = self.positions(key) else { return .None; }
        .Some(self.removeEntry(at: index).1)
    }

    /// Removes and returns the entry at `index`. Later entries move up
    /// one place; O(n).
    ///
    /// # Errors
    ///
    /// Panics when `index` is outside `0..<count`.
    ///
    /// # Examples
    ///
    /// ```
    /// var d: OrderedDictionary[String, Int64] = ["a": 1, "b": 2];
    /// d.removeEntry(at: 0);  // ("a", 1)
    /// ```
    public mutating func removeEntry(at index: Int64) -> (K, V) {
        if index < 0 or index >= self.entries.count {
            fatalError("OrderedDictionary.removeEntry(at:): index out of range")
        }
        let removed = self.entries.remove(at: index);
        self.positions.remove(removed.0);
        self.reindex(from: index);
        removed
    }

    /// Removes and returns the most recently inserted entry, or `null`
    /// when empty. O(1).
    ///
    /// # Examples
    ///
    /// ```
    /// var d: OrderedDictionary[String, Int64] = ["a": 1, "b": 2];
    /// d.popLast();  // Some(("b", 2))
    /// ```
    public mutating func popLast() -> (K, V)? {
        guard let .Some(entry) = self.entries.popLast() else { return .None; }
        self.positions.remove(entry.0);
        .Some(entry)
    }

    /// Removes every entry, keeping no allocation.
    ///
    /// # Examples
    ///
    /// ```
    /// var d: OrderedDictionary[String, Int64] = ["a": 1];
    /// d.clear();
    /// d.isEmpty;  // true
    /// ```
    public mutating func clear() {
        self.entries.clear();
        self.positions.clear();
    }

    /// Keeps only the entries for which `predicate` returns `true`,
    /// preserving their relative order. O(n).
    ///
    /// # Examples
    ///
    /// ```
    /// var d: OrderedDictionary[String, Int64] = ["a": 1, "b": 2, "c": 3];
    /// d.retain(where: { (k, v) in v != 2 });
    /// d.keys;  // ["a", "c"]
    /// ```
    public mutating func retain(where predicate: (K, V) -> Bool) {
        var kept = Array[(K, V)](capacity: self.entries.count);
        for entry in self.entries.iter() {
            if predicate(entry.0, entry.1) {
                kept.append(entry)
            }
        }
        if kept.count == self.entries.count { return; }
        self.entries = kept;
        self.positions.clear();
        self.reindex(from: 0);
    }

    /// Sorts the entries in place by key. Keys are unique, so the
    /// result is fully determined. O(n log n).
    ///
    /// # Examples
    ///
    /// ```
    /// var d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.sort(by: { (x, y) in x.0 < y.0 });
    /// d.keys;  // ["a", "b"]
    /// ```
    public mutating func sort(by areInIncreasingOrder: ((K, V), (K, V)) -> Bool) {
        self.entries.sort(by: areInIncreasingOrder);
        self.reindex(from: 0);
    }

    /// Rewrites `positions` for every entry at or after `start`. Called
    /// after anything that shifts `entries`.
    private mutating func reindex(from start: Int64) {
        var i = start;
        while i < self.entries.count {
            self.positions.insert(self.entries(i).0, i);
            i = i + 1
        }
    }

    // ========================================================================
    // ITERATION
    // ========================================================================

    /// Iterates `(key, value)` pairs in insertion order.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// for (k, v) in d { }  // ("b", 1), then ("a", 2)
    /// ```
    public func iter() -> ArrayIterator[(K, V)] {
        self.entries.iter()
    }

    /// Converts to an unordered `Dictionary` with the same entries.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["a": 1];
    /// d.toDictionary();  // ["a": 1]
    /// ```
    public func toDictionary() -> Dictionary[K, V, H] {
        Dictionary[K, V, H](from: self.entries)
    }

    // ========================================================================
    // CLONEABLE
    // ========================================================================

    /// Returns a copy that shares storage until either side is mutated.
    public func clone() -> OrderedDictionary[K, V, H] {
        OrderedDictionary(entries: self.entries.clone(), positions: self.positions.clone())
    }
}

// ============================================================================
// CONDITIONAL CONFORMANCES
// ============================================================================

/// Two ordered dictionaries are equal when they hold the same entries
/// **in the same order**. Compare `toDictionary()` results to ignore
/// order.
extend OrderedDictionary[K, V, H]: Equatable where K: Hashable, V: Equatable, H: Hasher, H: Defaultable {
    /// Returns `true` if both hold equal entries in the same order.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: OrderedDictionary[String, Int64] = ["a": 1, "b": 2];
    /// let b: OrderedDictionary[String, Int64] = ["b": 2, "a": 1];
    /// a == b;  // false — same entries, different order
    /// ```
    public func isEqual(to other: OrderedDictionary[K, V, H]) -> Bool {
        if self.count != other.count { return false; }
        var i: Int64 = 0;
        while i < self.count {
            let mine = self.entries(i);
            let theirs = other.entries(i);
            if not mine.0.isEqual(to: theirs.0) { return false; }
            if not mine.1.isEqual(to: theirs.1) { return false; }
            i = i + 1
        }
        true
    }
}

/// Formats as `[k: v, ...]` in insertion order, matching `Dictionary`.
extend OrderedDictionary[K, V, H]: Formattable where K: Hashable, K: Formattable, V: Formattable, H: Hasher, H: Defaultable {
    /// Writes `[k1: v1, k2: v2]` in insertion order; `[:]` when empty.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// "\(d)";  // "[b: 1, a: 2]"
    /// ```
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        if self.isEmpty {
            writer.append("[:]");
            return;
        }
        writer.append(char: '[');
        var first = true;
        for entry in self.entries.iter() {
            if not first {
                writer.append(", ")
            }
            first = false;
            entry.0.format(into: writer, options);
            writer.append(": ");
            entry.1.format(into: writer, options)
        }
        writer.append(char: ']')
    }
}

/// `["a": 1, "b": 2]` literal syntax, inserted in written order.
extend OrderedDictionary[K, V, H]: std.core._ExpressibleByDictionaryLiteral, std.core.ExpressibleByDictionaryLiteral, std.core.Defaultable where K: Hashable, H: Hasher, H: Defaultable {
    /// Key type for the literal protocol — matches `K`.
    type Key = K
    /// Value type for the literal protocol — matches `V`.
    type Value = V

    /// @name Literal Bridge
    /// Compiler-emitted bridge for `[k: v, ...]` literals. Not called
    /// by user code.
    ///
    /// # Safety
    ///
    /// The compiler guarantees `_dictionaryLiteralPointer` points to
    /// exactly `_dictionaryLiteralCount` initialized `(K, V)` pairs.
    public init(consuming _dictionaryLiteralPointer: lang.ptr[(K, V)], consuming _dictionaryLiteralCount: lang.i64) {
        // Release the literal's originals: the slice clones what it reads.
        let elements = LiteralSlice(pointer: _dictionaryLiteralPointer, count: _dictionaryLiteralCount);
        self.init(dictionaryLiteral: elements);
        unsafe elements.dropElements()
    }

    /// @name Dictionary Literal
    /// Creates an ordered dictionary from a literal, keeping the order
    /// the entries were written in. A repeated key keeps its first
    /// position and takes the last value.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: OrderedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.keys;  // ["b", "a"]
    /// ```
    public init(dictionaryLiteral elements: LiteralSlice[(K, V)]) {
        self.init();
        var iter = elements.iter();
        while let .Some(pair) = iter.next() {
            self.insert(pair.0, pair.1);
        }
    }
}
