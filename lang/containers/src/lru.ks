// LruCache: a bounded map that evicts the least recently used entry.

module containers.lru

/// One cache entry, linked into the recency list by node index.
struct LruNode[K, V] {
    var key: K
    var value: V
    /// The next more recently used node, or `-1` for the most recent.
    var newer: Int64
    /// The next less recently used node, or `-1` for the least recent.
    var older: Int64

    /// Lends the value mutably.
    mutating func lendValue() -> Optional[&mutating V] {
        let value = &mutating self.value;
        let result: Optional[&mutating V] = .Some(value);
        result
    }
}

/// A map with a fixed capacity that, when full, makes room by evicting
/// the entry used least recently.
///
/// `lookup`, `insert` and a `&mutating` binding through the subscript
/// count as a use and move the entry to the front; `peek`, `contains`,
/// reading through the subscript and iteration don't. Every operation is
/// O(1) on average.
///
/// `H` picks the hasher for the key index, as in `Dictionary`.
///
/// # Examples
///
/// ```
/// var cache = LruCache[String, Int64](capacity: 2);
/// cache.insert("a", 1);
/// cache.insert("b", 2);
/// cache.lookup("a");              // Some(1): "a" is now most recent
/// cache.insert("c", 3);           // evicts "b", returns Some(("b", 2))
/// cache.contains("b");            // false
/// cache.keys;                     // ["c", "a"], most recent first
/// let n = cache.lookup("d", orInsert: { 4 });   // computes and stores 4
/// if let .Some(&mutating v) = cache("a") { v = v + 10; }   // in place
/// ```
///
/// # Representation
///
/// `nodes` holds the entries, linked into a doubly linked recency list by
/// index (`newest` .. `oldest`). `positions` maps each key to its node.
/// Slots freed by `remove` are kept in `freeNodes` and reused.
public struct LruCache[K, V, H = DefaultHasher]: Iterable, Cloneable where K: Hashable, H: Hasher, H: Defaultable {
    type Item = (K, V)
    type TargetIterator = LruIterator[K, V]

    var nodes: Array[LruNode[K, V]]
    var positions: Dictionary[K, Int64, H]
    var freeNodes: Array[Int64]
    /// Most recently used node, or `-1` when empty.
    var newest: Int64
    /// Least recently used node, or `-1` when empty.
    var oldest: Int64
    var limit: Int64

    /// @name With Capacity
    /// Creates an empty cache that holds at most `capacity` entries.
    ///
    /// # Errors
    ///
    /// Panics when `capacity` is not positive.
    public init(capacity capacity: Int64) {
        if capacity <= 0 { fatalError("LruCache(capacity:): capacity must be positive"); }
        self.nodes = Array[LruNode[K, V]]();
        self.positions = Dictionary[K, Int64, H]();
        self.freeNodes = Array[Int64]();
        self.newest = -1;
        self.oldest = -1;
        self.limit = capacity;
    }

    init(nodes nodes: Array[LruNode[K, V]], positions positions: Dictionary[K, Int64, H], freeNodes freeNodes: Array[Int64], newest newest: Int64, oldest oldest: Int64, limit limit: Int64) {
        self.nodes = nodes;
        self.positions = positions;
        self.freeNodes = freeNodes;
        self.newest = newest;
        self.oldest = oldest;
        self.limit = limit;
    }

    // ========================================================================
    // PROPERTIES
    // ========================================================================

    /// The most entries the cache holds before evicting.
    public var capacity: Int64 { self.limit }

    /// The number of entries. O(1).
    public var count: Int64 { self.positions.count }

    /// `true` when the cache is empty. O(1).
    public var isEmpty: Bool { self.positions.isEmpty }

    /// The keys from most to least recently used.
    public var keys: Array[K] {
        var result = Array[K](capacity: self.count);
        var n = self.newest;
        while n >= 0 {
            let node = self.nodes(n);
            result.append(node.key);
            n = node.older
        }
        result
    }

    /// The values from most to least recently used.
    public var values: Array[V] {
        var result = Array[V](capacity: self.count);
        var n = self.newest;
        while n >= 0 {
            let node = self.nodes(n);
            result.append(node.value);
            n = node.older
        }
        result
    }

    /// The most recently used entry, without counting as a use.
    public var mostRecent: (K, V)? {
        if self.newest < 0 { return .None; }
        let node = self.nodes(self.newest);
        .Some((node.key, node.value))
    }

    /// The least recently used entry (the next to be evicted), without
    /// counting as a use.
    public var leastRecent: (K, V)? {
        if self.oldest < 0 { return .None; }
        let node = self.nodes(self.oldest);
        .Some((node.key, node.value))
    }

    // ========================================================================
    // LOOKUP
    // ========================================================================

    /// Returns the value for `key` and marks it most recently used, or
    /// `null` when absent.
    public mutating func lookup(key: K) -> V? {
        guard let .Some(n) = self.positions(key) else { return .None; }
        self.moveToFront(n);
        .Some(self.nodes(n).value)
    }

    /// Returns the value for `key`, marking it most recently used. When
    /// absent, stores the value `make` returns and returns that, evicting
    /// the least recently used entry if the cache is full.
    public mutating func lookup(key: K, orInsert make: () -> V) -> V {
        if let .Some(n) = self.positions(key) {
            self.moveToFront(n);
            return self.nodes(n).value
        }
        let value = make();
        let _ = self.insert(key, value);
        value
    }

    /// @name Key
    /// The value for `key`, or `null` when absent.
    ///
    /// Reading doesn't count as a use, like `peek`. Binding with
    /// `&mutating` changes the value in place and does count as a use:
    /// `if let .Some(&mutating v) = cache(key) { v = v + 1; }`.
    ///
    /// Assigning `.Some(v)` inserts like `insert` (and may evict);
    /// assigning `null` removes.
    public subscript(key: K)? -> V {
        ref {
            guard let .Some(n) = self.positions(key) else { return null; }
            let value = &self.nodes(n).value;
            .Some(value)
        }
        mutating ref {
            guard let .Some(n) = self.positions(key) else { return null; }
            self.moveToFront(n);
            self.nodes(n).lendValue()
        }
        set {
            match newValue {
                .Some(value) => { let _ = self.insert(key, value); },
                .None => { let _ = self.remove(key); },
            }
        }
    }

    /// Returns the value for `key` without changing its recency.
    public func peek(key: K) -> V? {
        guard let .Some(n) = self.positions(key) else { return .None; }
        .Some(self.nodes(n).value)
    }

    /// Returns `true` if `key` is cached, without changing its recency.
    public func contains(key: K) -> Bool {
        self.positions.contains(key)
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Stores `value` under `key` as the most recently used entry.
    ///
    /// Replacing an existing key never evicts. Adding a new key to a full
    /// cache evicts the least recently used entry and returns it.
    public mutating func insert(key: K, value: V) -> (K, V)? {
        if let .Some(n) = self.positions(key) {
            self.nodes(n).value = value;
            self.moveToFront(n);
            return .None
        }
        let evicted: (K, V)? = if self.count >= self.limit { self.popLeastRecent() } else { .None };
        let n = self.allocate(LruNode(key: key, value: value, newer: -1, older: -1));
        self.positions.insert(key, n);
        self.linkAtFront(n);
        evicted
    }

    /// Removes `key`, returning its value, or `null` when absent.
    public mutating func remove(key: K) -> V? {
        guard let .Some(n) = self.positions(key) else { return .None; }
        .Some(self.removeNode(n).1)
    }

    /// Removes and returns the least recently used entry, or `null` when
    /// empty.
    public mutating func popLeastRecent() -> (K, V)? {
        if self.oldest < 0 { return .None; }
        .Some(self.removeNode(self.oldest))
    }

    /// Changes the capacity, evicting least recently used entries until
    /// the cache fits.
    ///
    /// # Errors
    ///
    /// Panics when `capacity` is not positive.
    public mutating func resize(to capacity: Int64) {
        if capacity <= 0 { fatalError("LruCache.resize(to:): capacity must be positive"); }
        self.limit = capacity;
        while self.count > self.limit {
            self.popLeastRecent();
        }
    }

    /// Removes every entry.
    public mutating func clear() {
        self.nodes = Array[LruNode[K, V]]();
        self.positions = Dictionary[K, Int64, H]();
        self.freeNodes = Array[Int64]();
        self.newest = -1;
        self.oldest = -1;
    }

    /// Iterates `(key, value)` pairs from most to least recently used,
    /// without counting as a use.
    public func iter() -> LruIterator[K, V] {
        LruIterator(nodes: self.nodes, cursor: self.newest)
    }

    public func clone() -> LruCache[K, V, H] {
        LruCache(nodes: self.nodes.clone(), positions: self.positions.clone(), freeNodes: self.freeNodes.clone(), newest: self.newest, oldest: self.oldest, limit: self.limit)
    }

    // ========================================================================
    // RECENCY LIST (Internal)
    // ========================================================================

    /// Stores `node` in a free slot or a new one and returns its index.
    mutating func allocate(node: LruNode[K, V]) -> Int64 {
        if let .Some(slot) = self.freeNodes.popLast() {
            self.nodes(slot) = node;
            return slot
        }
        self.nodes.append(node);
        self.nodes.count - 1
    }

    /// Unlinks node `n`, frees its slot and returns its entry.
    mutating func removeNode(n: Int64) -> (K, V) {
        self.unlink(n);
        let node = self.nodes(n);
        self.positions.remove(node.key);
        self.freeNodes.append(n);
        (node.key, node.value)
    }

    /// Moves linked node `n` to the most recent end.
    mutating func moveToFront(n: Int64) {
        if n == self.newest { return; }
        self.unlink(n);
        self.linkAtFront(n);
    }

    /// Links unlinked node `n` in as the most recent.
    mutating func linkAtFront(n: Int64) {
        self.setLinks(n, newer: -1, older: self.newest);
        if self.newest >= 0 { self.setNewer(of: self.newest, to: n); }
        self.newest = n;
        if self.oldest < 0 { self.oldest = n; }
    }

    /// Takes node `n` out of the recency list, joining its neighbours.
    mutating func unlink(n: Int64) {
        let node = self.nodes(n);
        if node.newer >= 0 { self.setOlder(of: node.newer, to: node.older); } else { self.newest = node.older; }
        if node.older >= 0 { self.setNewer(of: node.older, to: node.newer); } else { self.oldest = node.newer; }
        self.setLinks(n, newer: -1, older: -1);
    }

    mutating func setLinks(n: Int64, newer newer: Int64, older older: Int64) {
        self.nodes(n).newer = newer;
        self.nodes(n).older = older;
    }

    mutating func setNewer(of n: Int64, to newer: Int64) {
        self.nodes(n).newer = newer;
    }

    mutating func setOlder(of n: Int64, to older: Int64) {
        self.nodes(n).older = older;
    }
}

/// Two caches are equal when they hold the same entries in the same
/// recency order. Capacity isn't compared.
extend LruCache[K, V, H]: Equatable where V: Equatable {
    public func isEqual(to other: LruCache[K, V, H]) -> Bool {
        if self.count != other.count { return false; }
        var mine = self.iter();
        var theirs = other.iter();
        while let .Some(entry) = mine.next() {
            let otherEntry = theirs.next().unwrap();
            if not (entry.0 == otherEntry.0 and entry.1 == otherEntry.1) { return false; }
        }
        true
    }
}

extend LruCache[K, V, H]: Formattable where K: Formattable, V: Formattable {
    /// Writes `{key: value, ...}` from most to least recently used.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(char: '{');
        var first = true;
        var iter = self.iter();
        while let .Some(entry) = iter.next() {
            if not first { writer.append(", "); }
            first = false;
            entry.0.format(into: writer, options);
            writer.append(": ");
            entry.1.format(into: writer, options)
        }
        writer.append(char: '}')
    }
}

/// Iterator over an `LruCache`'s entries from most to least recently
/// used. Holds its own copy-on-write share of the nodes.
public struct LruIterator[K, V]: Iterator {
    type Item = (K, V)

    var nodes: Array[LruNode[K, V]]
    var cursor: Int64

    init(nodes nodes: Array[LruNode[K, V]], cursor cursor: Int64) {
        self.nodes = nodes;
        self.cursor = cursor;
    }

    public mutating func next() -> (K, V)? {
        if self.cursor < 0 { return .None; }
        let node = self.nodes(self.cursor);
        self.cursor = node.older;
        .Some((node.key, node.value))
    }
}
