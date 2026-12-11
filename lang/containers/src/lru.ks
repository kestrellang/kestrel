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
}

/// A map with a fixed capacity that, when full, makes room by evicting
/// the entry used least recently.
///
/// `lookup` and `insert` count as a use and move the entry to the front;
/// `peek` and `contains` don't. Every operation is O(1) on average.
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
/// ```
///
/// # Representation
///
/// `nodes` holds the entries, linked into a doubly linked recency list by
/// index (`newest` .. `oldest`). `positions` maps each key to its node.
/// Slots freed by `remove` are kept in `freeNodes` and reused.
public struct LruCache[K, V]: Cloneable where K: Hashable {
    var nodes: Array[LruNode[K, V]]
    var positions: Dictionary[K, Int64]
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
        self.positions = Dictionary[K, Int64]();
        self.freeNodes = Array[Int64]();
        self.newest = -1;
        self.oldest = -1;
        self.limit = capacity;
    }

    init(nodes nodes: Array[LruNode[K, V]], positions positions: Dictionary[K, Int64], freeNodes freeNodes: Array[Int64], newest newest: Int64, oldest oldest: Int64, limit limit: Int64) {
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
            var node = self.nodes(n);
            node.value = value;
            self.nodes(n) = node;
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
        self.positions = Dictionary[K, Int64]();
        self.freeNodes = Array[Int64]();
        self.newest = -1;
        self.oldest = -1;
    }

    public func clone() -> LruCache[K, V] {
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
        var node = self.nodes(n);
        node.newer = newer;
        node.older = older;
        self.nodes(n) = node;
    }

    mutating func setNewer(of n: Int64, to newer: Int64) {
        var node = self.nodes(n);
        node.newer = newer;
        self.nodes(n) = node;
    }

    mutating func setOlder(of n: Int64, to older: Int64) {
        var node = self.nodes(n);
        node.older = older;
        self.nodes(n) = node;
    }
}
