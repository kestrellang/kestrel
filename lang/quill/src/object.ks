/// Insertion-ordered, string-keyed map used as the payload of `Value.Obj`.
///
/// Config formats are edited by hand, so a decode/encode round trip must
/// keep keys in the order the author wrote them. `Object` stores entries
/// in an array (the order) and keeps a key-to-position index beside it
/// for O(1) lookup.
///
/// # Examples
///
/// ```
/// var obj: Object = ["name": Value.Str("quill"), "version": Value.Int(2)];
/// obj.insert("license", Value.Str("MIT"));
/// obj.keys;              // ["name", "version", "license"]
/// obj("version");        // Some(.Int(2))
/// ```

module quill.object

import quill.value.(Value)

// ============================================================================
// OBJECT
// ============================================================================

/// An insertion-ordered map from `String` keys to `Value`s.
///
/// Iterating yields `(key, value)` pairs in insertion order. Re-inserting
/// an existing key replaces its value in place without moving it.
/// Removing a key shifts later entries down, so removal is O(n).
///
/// # Representation
///
/// Two fields: `entries`, the ordered `(key, value)` pairs, and
/// `positions`, each key's index in `entries`. `positions` is derived
/// from `entries` and is rebuilt whenever a removal shifts them.
public struct Object: Iterable, Cloneable {
    type Item = (String, Value)
    type TargetIterator = ArrayIterator[(String, Value)]

    var entries: [(String, Value)]
    var positions: [String: Int64]

    /// Creates an empty object.
    public init() {
        self.entries = [];
        self.positions = [:];
    }

    /// The number of entries.
    public var count: Int64 { self.entries.count }

    /// `true` when the object has no entries.
    public var isEmpty: Bool { self.entries.isEmpty }

    /// The keys, in insertion order.
    public var keys: [String] {
        var result: [String] = [];
        for (key, _) in self.entries.iter() {
            result.append(key)
        }
        result
    }

    /// The value stored under `key`, or `null` when absent.
    ///
    /// # Examples
    ///
    /// ```
    /// let obj: Object = ["x": Value.Int(1)];
    /// obj("x");   // Some(.Int(1))
    /// obj("y");   // null
    /// ```
    public subscript(key: String)? -> Value {
        get {
            guard let some index = self.positions(key) else { return null; }
            .Some(self.entries(index).1.clone())
        }
    }

    /// Returns `true` if `key` is present.
    public func contains(key: String) -> Bool {
        self.positions.contains(key)
    }

    /// Inserts `value` under `key`, returning the value it replaced.
    ///
    /// A new key is appended at the end; an existing key keeps its
    /// position and only its value changes.
    public mutating func insert(key: String, value: Value) -> Value? {
        if let some index = self.positions(key) {
            let old = self.entries(index).1.clone();
            self.entries(index) = (key, value);
            return .Some(old)
        }
        self.positions.insert(key.clone(), self.entries.count);
        self.entries.append((key, value));
        null
    }

    /// Removes `key`, returning its value, or `null` when absent.
    ///
    /// Later entries move up one place, so this is O(n).
    public mutating func remove(key: String) -> Value? {
        guard let some index = self.positions(key) else { return null; }
        let removed = self.entries.remove(at: index);
        self.reindex();
        .Some(removed.1)
    }

    /// Rebuilds `positions` from `entries` after a shift.
    mutating func reindex() {
        var positions: [String: Int64] = [:];
        for (index, entry) in self.entries.iter().enumerate() {
            positions.insert(entry.0.clone(), index)
        }
        self.positions = positions;
    }

    /// Iterates `(key, value)` pairs in insertion order.
    public func iter() -> ArrayIterator[(String, Value)] {
        self.entries.iter()
    }

    /// Returns a deep copy of every key and value.
    public func clone() -> Object {
        Object(entries: self.entries.clone(), positions: self.positions.clone())
    }

    /// Wraps already-consistent storage. Callers keep `positions` in sync.
    init(entries entries: [(String, Value)], positions positions: [String: Int64]) {
        self.entries = entries;
        self.positions = positions;
    }
}

// ============================================================================
// LITERALS
// ============================================================================

/// Builds an object from `["key": value, ...]`, keeping literal order.
/// A repeated key keeps its first position and its last value.
extend Object: ExpressibleByDictionaryLiteral, Defaultable {
    type Key = String
    type Value = quill.value.Value

    public init(dictionaryLiteral elements: LiteralSlice[(String, quill.value.Value)]) {
        self.init();
        var iter = elements.iter();
        while let some pair = iter.next() {
            let _ = self.insert(pair.0, pair.1);
        }
    }
}
