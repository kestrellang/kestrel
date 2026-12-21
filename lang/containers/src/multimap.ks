// MultiMap: a map from each key to any number of values.

module containers.multimap

/// A map where one key can hold several values, kept in insertion order
/// per key.
///
/// Adding a value and looking up a key are O(1) on average. A key with no
/// values left is removed, so `keyCount` only counts keys that hold
/// something. `count` is the number of `(key, value)` pairs.
///
/// Iteration yields every `(key, value)` pair, keys in hash order and
/// each key's values in insertion order.
///
/// `H` picks the hasher, as in `Dictionary`.
///
/// # Examples
///
/// ```
/// var tags = MultiMap[String, String]();
/// tags.insert("fruit", "apple");
/// tags.insert("fruit", "pear");
/// tags.insert("veg", "leek");
/// tags("fruit");                 // ["apple", "pear"]
/// tags("nut");                   // []
/// tags.count;                    // 3
/// tags.remove("fruit", "apple"); // true
/// ```
///
/// # Representation
///
/// `buckets` maps each key to a non-empty array of its values. `total`
/// caches the number of pairs.
public struct MultiMap[K, V, H = DefaultHasher]: Iterable, Cloneable where K: Hashable, H: Hasher, H: Defaultable {
    type Item = (K, V)
    type TargetIterator = MultiMapIterator[K, V]

    var buckets: Dictionary[K, Array[V], H]
    var total: Int64

    /// @name Empty
    /// Creates an empty multimap with no allocation.
    public init() {
        self.buckets = Dictionary[K, Array[V], H]();
        self.total = 0;
    }

    /// @name From Pairs
    /// Creates a multimap holding every `(key, value)` pair an iterable
    /// produces.
    public init[I](from pairs: I) where I: Iterable, I: not Static, I.Item = (K, V) {
        self.init();
        var iter = pairs.iter();
        while let .Some(pair) = iter.next() {
            self.insert(pair.0, pair.1);
        }
    }

    init(buckets buckets: Dictionary[K, Array[V], H], total total: Int64) {
        self.buckets = buckets;
        self.total = total;
    }

    // ========================================================================
    // PROPERTIES
    // ========================================================================

    /// The number of `(key, value)` pairs. O(1).
    public var count: Int64 { self.total }

    /// The number of keys that hold at least one value. O(1).
    public var keyCount: Int64 { self.buckets.count }

    /// `true` when the multimap holds no pairs. O(1).
    public var isEmpty: Bool { self.total == 0 }

    /// Every key that holds a value, in hash order.
    public var keys: Array[K] {
        var result = Array[K](capacity: self.buckets.count);
        for (key, _) in self.buckets {
            result.append(key);
        }
        result
    }

    // ========================================================================
    // LOOKUP
    // ========================================================================

    /// @name Key
    /// The values for `key` in insertion order; empty when it has none.
    public subscript(key: K) -> Array[V] {
        get {
            guard let .Some(values) = self.buckets(key) else { return Array[V](); }
            values
        }
    }

    /// Returns `true` if `key` holds at least one value.
    public func contains(key: K) -> Bool {
        self.buckets.contains(key)
    }

    /// How many values `key` holds.
    public func valueCount(for key: K) -> Int64 {
        guard let .Some(values) = self.buckets(key) else { return 0; }
        values.count
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Adds `value` after any values `key` already holds.
    public mutating func insert(key: K, value: V) {
        self.total = self.total + 1;
        if let .Some(&mutating values) = self.buckets(key) {
            values.append(value);
            return;
        }
        var values = Array[V]();
        values.append(value);
        let _ = self.buckets.insert(key, values);
    }

    /// Adds every value an iterable produces under `key`, in order.
    public mutating func insert[I](key: K, contentsOf values: I) where I: Iterable, I: not Static, I.Item = V {
        var iter = values.iter();
        while let .Some(value) = iter.next() {
            self.insert(key, value);
        }
    }

    /// Replaces every value of `key` with `values`, returning the old
    /// ones. An empty `values` removes the key.
    public mutating func replaceValues(for key: K, with values: Array[V]) -> Array[V] {
        let old = self.removeAll(for: key);
        if values.isEmpty { return old; }
        self.total = self.total + values.count;
        let _ = self.buckets.insert(key, values);
        old
    }

    /// Removes `key` and returns all its values, in insertion order.
    public mutating func removeAll(for key: K) -> Array[V] {
        guard let .Some(values) = self.buckets.remove(key) else { return Array[V](); }
        self.total = self.total - values.count;
        values
    }

    /// Keeps only the pairs for which `predicate` returns `true`.
    public mutating func retain(where predicate: (K, V) -> Bool) {
        var emptied = Array[K]();
        var removed: Int64 = 0;
        for key in self.keys {
            if let .Some(&mutating values) = self.buckets(key) {
                let before = values.count;
                values.retain(where: { predicate(key, it) });
                removed = removed + before - values.count;
                if values.isEmpty { emptied.append(key); }
            }
        }
        for key in emptied {
            let _ = self.buckets.remove(key);
        }
        self.total = self.total - removed;
    }

    /// Removes every pair.
    public mutating func clear() {
        self.buckets.clear();
        self.total = 0;
    }

    // ========================================================================
    // ITERATION
    // ========================================================================

    /// Iterates every `(key, value)` pair: keys in hash order, each key's
    /// values in insertion order.
    public func iter() -> MultiMapIterator[K, V] {
        MultiMapIterator(buckets: self.buckets.iter())
    }

    public func clone() -> MultiMap[K, V, H] {
        MultiMap(buckets: self.buckets.clone(), total: self.total)
    }
}

extend MultiMap[K, V, H] where V: Equatable {
    /// Returns `true` if `key` holds `value`.
    public func contains(key: K, value: V) -> Bool {
        guard let .Some(values) = self.buckets(key) else { return false; }
        values.contains(value)
    }

    /// Removes the first `value` under `key`, returning `true` if there
    /// was one.
    public mutating func remove(key: K, value: V) -> Bool {
        let index = self.position(of: value, for: key);
        if index < 0 { return false; }
        self.total = self.total - 1;
        if self.valueCount(for: key) == 1 {
            let _ = self.buckets.remove(key);
            return true
        }
        if let .Some(&mutating values) = self.buckets(key) { let _ = values.remove(at: index); }
        true
    }

    /// The index of the first `value` under `key`, or `-1`.
    func position(of value: V, for key: K) -> Int64 {
        guard let .Some(values) = self.buckets(key) else { return -1; }
        guard let .Some(index) = values.firstIndex(of: value) else { return -1; }
        index
    }
}

/// Two multimaps are equal when every key holds the same values in the
/// same order.
extend MultiMap[K, V, H]: Equatable where V: Equatable {
    public func isEqual(to other: MultiMap[K, V, H]) -> Bool {
        if self.total != other.total or self.buckets.count != other.buckets.count { return false; }
        for (key, values) in self.buckets {
            guard let .Some(theirs) = other.buckets(key) else { return false; }
            if not (values == theirs) { return false; }
        }
        true
    }
}

extend MultiMap[K, V, H]: Formattable where K: Formattable, V: Formattable {
    /// Writes `{a: [1, 2], b: [3]}`, keys in hash order.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(char: '{');
        var firstKey = true;
        for (key, values) in self.buckets {
            if not firstKey { writer.append(", "); }
            firstKey = false;
            key.format(into: writer, options);
            writer.append(": [");
            for (i, value) in values.iter().enumerate() {
                if i > 0 { writer.append(", "); }
                value.format(into: writer, options);
            }
            writer.append(char: ']');
        }
        writer.append(char: '}')
    }
}

/// Iterator over a `MultiMap`'s `(key, value)` pairs.
public struct MultiMapIterator[K, V]: Iterator {
    type Item = (K, V)

    var buckets: DictionaryIterator[K, Array[V], GlobalAllocator]
    /// The bucket being drained, with its key.
    var current: (K, Array[V])?
    /// The next value to yield from `current`.
    var position: Int64

    init(buckets buckets: DictionaryIterator[K, Array[V], GlobalAllocator]) {
        self.buckets = buckets;
        self.current = .None;
        self.position = 0;
    }

    public mutating func next() -> (K, V)? {
        loop {
            if let .Some(bucket) = self.current {
                if self.position < bucket.1.count {
                    let position = self.position;
                    self.position = position + 1;
                    return .Some((bucket.0, bucket.1(position)));
                }
            }
            guard let .Some(bucket) = self.buckets.next() else { return .None; }
            self.current = .Some(bucket);
            self.position = 0;
        }
    }
}
