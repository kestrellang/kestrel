// SortedDictionary[K, V] - B-tree map that iterates in key order

module std.collections

import std.core.(Bool, Equatable, Cloneable, Comparable, Defaultable, Ordering, fatalError)
import std.text.(Formattable, Formatter, FormatOptions)
import std.numeric.(Int64)
import std.result.(Optional)
import std.memory.(LiteralSlice)
import std.iter.(Iterator, Iterable)
import std.collections.(Array)

// ============================================================================
// TREE SHAPE
// ============================================================================

/// The B-tree's minimum degree `t`. Every node except the root holds
/// between `t - 1` and `2t - 1` keys; an internal node with `k` keys has
/// `k + 1` children. Six keeps nodes small enough that the per-node
/// linear work (shifting keys on insert/remove) stays cheap while the
/// tree stays shallow: a million keys fit in a tree of depth 8.
func sortedTreeMinDegree() -> Int64 { 6 }

/// The most keys a node may hold, `2t - 1`. A full node is split before
/// the insert path descends into it.
func sortedTreeMaxKeys() -> Int64 { 2 * sortedTreeMinDegree() - 1 }

// ============================================================================
// NODE
// ============================================================================

/// One B-tree node, stored by index in `SortedDictionary.nodes`.
///
/// Keys are strictly increasing. `values(i)` belongs to `keys(i)`. A
/// leaf has no children; an internal node with `n` keys has `n + 1`
/// child indices, and every key in `children(i)` sorts between
/// `keys(i - 1)` and `keys(i)`.
struct SortedNode[K, V]: Cloneable {
    var keys: Array[K]
    var values: Array[V]
    var children: Array[Int64]

    /// An empty leaf. Also used to blank out a freed slot so it holds
    /// no keys or values.
    init() {
        self.keys = Array[K]();
        self.values = Array[V]();
        self.children = Array[Int64]();
    }

    init(keys keys: Array[K], values values: Array[V], children children: Array[Int64]) {
        self.keys = keys;
        self.values = values;
        self.children = children;
    }

    /// `true` when the node has no children.
    var isLeaf: Bool { self.children.isEmpty }

    func clone() -> SortedNode[K, V] {
        SortedNode(keys: self.keys.clone(), values: self.values.clone(), children: self.children.clone())
    }
}

/// Binary-searches `node.keys` for `key`.
///
/// Returns `(true, i)` when `keys(i) == key`, otherwise `(false, i)`
/// where `i` is the first index whose key is greater than `key` — which
/// is also the child to descend into.
func sortedNodeSearch[K, V](node: SortedNode[K, V], key: K) -> (Bool, Int64) where K: Comparable {
    var low: Int64 = 0;
    var high = node.keys.count;
    while low < high {
        let mid = low + (high - low) / 2;
        match node.keys(mid).compare(key) {
            .Less => { low = mid + 1; },
            .Equal => { return (true, mid); },
            .Greater => { high = mid; }
        }
    }
    (false, low)
}

// ============================================================================
// ITERATOR
// ============================================================================

/// Iterator over a `SortedDictionary`'s entries in ascending key order.
///
/// Holds its own copy-on-write share of the tree, so mutating the
/// dictionary while iterating cannot invalidate it; the iterator keeps
/// seeing the entries as they were when it was created.
///
/// # Representation
///
/// `stack` is the path from the root to the next entry, as
/// `(node, nextKeyIndex)` pairs. The top of the stack is the node that
/// yields next.
public struct SortedDictionaryIterator[K, V]: Iterator {
    type Item = (K, V)

    var nodes: Array[SortedNode[K, V]]
    var stack: Array[(Int64, Int64)]

    /// Starts before the smallest key.
    init(nodes nodes: Array[SortedNode[K, V]], root root: Int64) {
        self.nodes = nodes;
        self.stack = Array[(Int64, Int64)]();
        self.pushLeftmost(from: root);
    }

    /// Resumes from an already-built path. Used by
    /// `SortedDictionary.iter(from:)`, which seeks with `Comparable`.
    init(nodes nodes: Array[SortedNode[K, V]], stack stack: Array[(Int64, Int64)]) {
        self.nodes = nodes;
        self.stack = stack;
    }

    /// Pushes `n` and its chain of first children, so the smallest key
    /// of the subtree is on top.
    mutating func pushLeftmost(from start: Int64) {
        var n = start;
        while n >= 0 {
            self.stack.append((n, 0));
            let node = self.nodes(n);
            if node.isLeaf { break; }
            n = node.children(0)
        }
    }

    /// Returns the next entry in ascending key order, or `null` when
    /// every entry has been yielded.
    public mutating func next() -> (K, V)? {
        loop {
            guard let .Some(top) = self.stack.popLast() else { return .None; }
            let node = self.nodes(top.0);
            let i = top.1;
            if i >= node.keys.count { continue; }
            self.stack.append((top.0, i + 1));
            if not node.isLeaf {
                self.pushLeftmost(from: node.children(i + 1));
            }
            return .Some((node.keys(i), node.values(i)))
        }
    }
}

// ============================================================================
// SORTED DICTIONARY
// ============================================================================

/// A map that keeps its keys sorted.
///
/// Iteration, `keys`, `values` and formatting all follow ascending key
/// order, whatever order the keys were inserted in. Because the keys
/// are ordered you can also ask for the smallest and largest entries,
/// the nearest key at or around a probe, and every entry within a
/// range. Keys only need to be `Comparable`, not `Hashable`.
///
/// Reach for `Dictionary` when you only need lookups, and for
/// `OrderedDictionary` when you need insertion order.
///
/// # Examples
///
/// ```
/// var scores: SortedDictionary[String, Int64] = ["mango": 3, "apple": 1];
/// scores.insert("kiwi", 2);
/// scores.keys;                      // ["apple", "kiwi", "mango"]
/// scores.first;                     // Some(("apple", 1))
/// scores.entry(atOrAfter: "b");     // Some(("kiwi", 2))
/// scores.entries(from: "b", upTo: "m");  // [("kiwi", 2)]
/// ```
///
/// # Representation
///
/// A B-tree with minimum degree 6, stored as an `Array` of nodes that
/// refer to their children by index. Slots freed by removals are kept
/// in `freeSlots` and reused by later inserts. `root` is `-1` when the
/// dictionary is empty.
///
/// # Guarantees
///
/// - Lookup, insert and remove are O(log n).
/// - `first`, `last`, `entry(atOrAfter:)` and `entry(atOrBefore:)` are
///   O(log n).
/// - Full iteration is O(n); `entries(from:upTo:)` is O(log n + k) for
///   `k` results.
/// - Copies share storage until one side is mutated (the node array is
///   copy-on-write).
public struct SortedDictionary[K, V]: Iterable, Cloneable where K: Comparable {
    /// `Iterable` element type — a `(key, value)` tuple.
    type Item = (K, V)
    /// Iterator type returned by `iter()`.
    type TargetIterator = SortedDictionaryIterator[K, V]

    /// Every node slot, live or free. Internal rather than private so
    /// the conditional extensions below can walk the tree.
    var nodes: Array[SortedNode[K, V]]
    /// Indices of slots in `nodes` that hold no live node.
    var freeSlots: Array[Int64]
    /// Index of the root node, or `-1` when empty.
    var root: Int64
    /// Number of entries.
    var size: Int64

    // ========================================================================
    // CONSTRUCTORS
    // ========================================================================

    /// @name Empty
    /// Creates an empty sorted dictionary with no allocation.
    ///
    /// # Examples
    ///
    /// ```
    /// let d = SortedDictionary[String, Int64]();
    /// d.count;  // 0
    /// ```
    public init() {
        self.nodes = Array[SortedNode[K, V]]();
        self.freeSlots = Array[Int64]();
        self.root = -1;
        self.size = 0;
    }

    /// @name From Pairs
    /// Creates a sorted dictionary from the `(key, value)` pairs an
    /// iterable produces. A repeated key takes the last value.
    ///
    /// # Examples
    ///
    /// ```
    /// let d = SortedDictionary(from: [("b", 1), ("a", 2), ("b", 3)]);
    /// d.keys;  // ["a", "b"]
    /// d("b");  // Some(3)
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
    init(nodes nodes: Array[SortedNode[K, V]], freeSlots freeSlots: Array[Int64], root root: Int64, size size: Int64) {
        self.nodes = nodes;
        self.freeSlots = freeSlots;
        self.root = root;
        self.size = size;
    }

    // ========================================================================
    // PROPERTIES
    // ========================================================================

    /// The number of entries. O(1).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[String, Int64] = ["a": 1, "b": 2];
    /// d.count;  // 2
    /// ```
    public var count: Int64 { self.size }

    /// `true` when the dictionary has no entries. O(1).
    ///
    /// # Examples
    ///
    /// ```
    /// SortedDictionary[String, Int64]().isEmpty;  // true
    /// ```
    public var isEmpty: Bool { self.size == 0 }

    /// The keys in ascending order. Allocates a new array; O(n).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.keys;  // ["a", "b"]
    /// ```
    public var keys: Array[K] {
        var result = Array[K](capacity: self.size);
        var iter = self.iter();
        while let .Some(entry) = iter.next() {
            result.append(entry.0)
        }
        result
    }

    /// The values in ascending order of their keys. Allocates a new
    /// array; O(n).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.values;  // [2, 1]
    /// ```
    public var values: Array[V] {
        var result = Array[V](capacity: self.size);
        var iter = self.iter();
        while let .Some(entry) = iter.next() {
            result.append(entry.1)
        }
        result
    }

    /// The entry with the smallest key, or `null` when empty. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.first;  // Some(("a", 2))
    /// ```
    public var first: (K, V)? {
        if self.root < 0 { return .None; }
        .Some(self.minEntry(below: self.root))
    }

    /// The entry with the largest key, or `null` when empty. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.last;  // Some(("b", 1))
    /// ```
    public var last: (K, V)? {
        if self.root < 0 { return .None; }
        .Some(self.maxEntry(below: self.root))
    }

    // ========================================================================
    // SUBSCRIPTS
    // ========================================================================

    /// @name Key
    /// The value stored under `key`, or `null` when absent.
    ///
    /// Assigning `.Some(v)` inserts or replaces; assigning `.None`
    /// removes the key.
    ///
    /// # Examples
    ///
    /// ```
    /// var d: SortedDictionary[String, Int64] = ["a": 1];
    /// d("a");             // Some(1)
    /// d("b") = .Some(2);
    /// d("a") = .None;
    /// d.keys;             // ["b"]
    /// ```
    public subscript(key: K) -> V? {
        get {
            guard let .Some(location) = self.find(key) else { return .None; }
            .Some(self.nodes(location.0).values(location.1))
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
    /// let d: SortedDictionary[String, Int64] = ["a": 1];
    /// d("z", default: 0);  // 0
    /// ```
    public subscript(key: K, default defaultValue: V) -> V {
        get {
            guard let .Some(location) = self.find(key) else { return defaultValue; }
            self.nodes(location.0).values(location.1)
        }
    }

    // ========================================================================
    // LOOKUP
    // ========================================================================

    /// Returns `true` if `key` is present. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[String, Int64] = ["a": 1];
    /// d.contains("a");  // true
    /// ```
    public func contains(key: K) -> Bool {
        self.find(key).isSome
    }

    /// Returns the entry with the smallest key `>= key`, or `null` when
    /// every key is smaller. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[Int64, String] = [10: "a", 20: "b"];
    /// d.entry(atOrAfter: 15);  // Some((20, "b"))
    /// d.entry(atOrAfter: 20);  // Some((20, "b"))
    /// d.entry(atOrAfter: 25);  // null
    /// ```
    public func entry(atOrAfter key: K) -> (K, V)? {
        var iter = self.iter(from: key);
        iter.next()
    }

    /// Returns the entry with the largest key `<= key`, or `null` when
    /// every key is larger. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[Int64, String] = [10: "a", 20: "b"];
    /// d.entry(atOrBefore: 15);  // Some((10, "a"))
    /// d.entry(atOrBefore: 5);   // null
    /// ```
    public func entry(atOrBefore key: K) -> (K, V)? {
        var best: (K, V)? = .None;
        var n = self.root;
        while n >= 0 {
            let node = self.nodes(n);
            let (found, i) = sortedNodeSearch(node, key);
            if found { return .Some((node.keys(i), node.values(i))); }
            // keys(i - 1) is the largest key in this node below `key`;
            // anything closer lives in children(i).
            if i > 0 { best = .Some((node.keys(i - 1), node.values(i - 1))); }
            if node.isLeaf { break; }
            n = node.children(i)
        }
        best
    }

    /// Returns the entries whose keys fall in `lower..<upper`, in
    /// ascending order. O(log n + k) for `k` results.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[Int64, String] = [1: "a", 5: "b", 9: "c"];
    /// d.entries(from: 2, upTo: 9);  // [(5, "b")]
    /// ```
    public func entries(from lower: K, upTo upper: K) -> Array[(K, V)] {
        var result = Array[(K, V)]();
        var iter = self.iter(from: lower);
        while let .Some(entry) = iter.next() {
            if entry.0 >= upper { break; }
            result.append(entry)
        }
        result
    }

    /// Locates `key`, returning `(node, index)` when present.
    func find(key: K) -> (Int64, Int64)? {
        var n = self.root;
        while n >= 0 {
            let node = self.nodes(n);
            let (found, i) = sortedNodeSearch(node, key);
            if found { return .Some((n, i)); }
            if node.isLeaf { return .None; }
            n = node.children(i)
        }
        .None
    }

    /// The smallest entry in the subtree rooted at `n`.
    func minEntry(below start: Int64) -> (K, V) {
        var node = self.nodes(start);
        while not node.isLeaf {
            node = self.nodes(node.children(0))
        }
        (node.keys(0), node.values(0))
    }

    /// The largest entry in the subtree rooted at `n`.
    func maxEntry(below start: Int64) -> (K, V) {
        var node = self.nodes(start);
        while not node.isLeaf {
            node = self.nodes(node.children(node.children.count - 1))
        }
        let last = node.keys.count - 1;
        (node.keys(last), node.values(last))
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Inserts `value` under `key`, returning the value it replaced.
    /// O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// var d = SortedDictionary[String, Int64]();
    /// d.insert("a", 1);  // null
    /// d.insert("a", 2);  // Some(1)
    /// ```
    public mutating func insert(key: K, value: V) -> V? {
        if let .Some(location) = self.find(key) {
            var node = self.take(location.0);
            let old = node.values(location.1);
            node.values(location.1) = value;
            self.put(location.0, node);
            return .Some(old)
        }
        self.size = self.size + 1;
        if self.root < 0 {
            var leaf = SortedNode[K, V]();
            leaf.keys.append(key);
            leaf.values.append(value);
            self.root = self.allocate(leaf);
            return .None
        }
        // Split a full root first so the descent below always has room
        // to push a median up into the parent.
        if self.nodes(self.root).keys.count == sortedTreeMaxKeys() {
            var newRoot = SortedNode[K, V]();
            newRoot.children.append(self.root);
            self.root = self.allocate(newRoot);
            self.splitChild(of: self.root, at: 0);
        }
        self.insertNonFull(startingAt: self.root, key, value);
        .None
    }

    /// Removes `key`, returning its value, or `null` when absent.
    /// O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// var d: SortedDictionary[String, Int64] = ["a": 1, "b": 2];
    /// d.remove("a");  // Some(1)
    /// d.keys;         // ["b"]
    /// ```
    public mutating func remove(key: K) -> V? {
        guard let .Some(location) = self.find(key) else { return .None; }
        let removed = self.nodes(location.0).values(location.1);
        self.size = self.size - 1;
        self.removeExisting(key);
        // Only the root may end up with no keys: drop it and let its
        // single child (if any) become the new root.
        let oldRoot = self.root;
        let rootNode = self.nodes(oldRoot);
        if rootNode.keys.isEmpty {
            self.root = if rootNode.isLeaf { -1 } else { rootNode.children(0) };
            self.release(oldRoot);
        }
        .Some(removed)
    }

    /// Removes and returns the entry with the smallest key, or `null`
    /// when empty. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// var d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.popFirst();  // Some(("a", 2))
    /// ```
    public mutating func popFirst() -> (K, V)? {
        guard let .Some(entry) = self.first else { return .None; }
        self.remove(entry.0);
        .Some(entry)
    }

    /// Removes and returns the entry with the largest key, or `null`
    /// when empty. O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// var d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.popLast();  // Some(("b", 1))
    /// ```
    public mutating func popLast() -> (K, V)? {
        guard let .Some(entry) = self.last else { return .None; }
        self.remove(entry.0);
        .Some(entry)
    }

    /// Removes every entry and frees all nodes.
    ///
    /// # Examples
    ///
    /// ```
    /// var d: SortedDictionary[String, Int64] = ["a": 1];
    /// d.clear();
    /// d.isEmpty;  // true
    /// ```
    public mutating func clear() {
        self.nodes = Array[SortedNode[K, V]]();
        self.freeSlots = Array[Int64]();
        self.root = -1;
        self.size = 0;
    }

    // ========================================================================
    // ITERATION
    // ========================================================================

    /// Iterates `(key, value)` pairs in ascending key order.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// for (k, v) in d { }  // ("a", 2), then ("b", 1)
    /// ```
    public func iter() -> SortedDictionaryIterator[K, V] {
        SortedDictionaryIterator(nodes: self.nodes, root: self.root)
    }

    /// Iterates `(key, value)` pairs in ascending key order, starting
    /// at the smallest key `>= lower`. Seeking is O(log n).
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[Int64, String] = [1: "a", 5: "b", 9: "c"];
    /// for (k, v) in d.iter(from: 4) { }  // (5, "b"), then (9, "c")
    /// ```
    public func iter(from lower: K) -> SortedDictionaryIterator[K, V] {
        // Record the search path; each entry's index is the first key
        // `>= lower` in that node, which is exactly where an in-order
        // walk resumes.
        var stack = Array[(Int64, Int64)]();
        var n = self.root;
        while n >= 0 {
            let node = self.nodes(n);
            let (found, i) = sortedNodeSearch(node, lower);
            stack.append((n, i));
            if found or node.isLeaf { break; }
            n = node.children(i)
        }
        SortedDictionaryIterator(nodes: self.nodes, stack: stack)
    }

    // ========================================================================
    // CLONEABLE
    // ========================================================================

    /// Returns a copy that shares storage until either side is mutated.
    public func clone() -> SortedDictionary[K, V] {
        SortedDictionary(nodes: self.nodes.clone(), freeSlots: self.freeSlots.clone(), root: self.root, size: self.size)
    }

    // ========================================================================
    // NODE STORAGE (Internal)
    // ========================================================================

    /// Moves node `n` out of its slot, leaving an empty node behind, so
    /// the caller holds the only reference and can mutate its arrays
    /// without a copy-on-write copy. Pair with `put`.
    mutating func take(n: Int64) -> SortedNode[K, V] {
        let node = self.nodes(n);
        self.nodes(n) = SortedNode[K, V]();
        node
    }

    /// Writes `node` back into slot `n`.
    mutating func put(n: Int64, node: SortedNode[K, V]) {
        self.nodes(n) = node;
    }

    /// Stores `node` in a free slot (or a new one) and returns its index.
    mutating func allocate(node: SortedNode[K, V]) -> Int64 {
        if let .Some(slot) = self.freeSlots.popLast() {
            self.nodes(slot) = node;
            return slot
        }
        self.nodes.append(node);
        self.nodes.count - 1
    }

    /// Blanks slot `n` and returns it to the free list.
    mutating func release(n: Int64) {
        self.nodes(n) = SortedNode[K, V]();
        self.freeSlots.append(n);
    }

    // ========================================================================
    // INSERT (Internal)
    // ========================================================================

    /// Splits the full child `children(i)` of `parent` in two, moving
    /// its median key up into `parent` at `i`. `parent` must not be full.
    mutating func splitChild(of parent: Int64, at i: Int64) {
        let t = sortedTreeMinDegree();
        let childIndex = self.nodes(parent).children(i);
        var child = self.take(childIndex);

        // Upper half (after the median) moves to a new right sibling.
        var right = SortedNode[K, V]();
        for j in t..<child.keys.count {
            right.keys.append(child.keys(j));
            right.values.append(child.values(j));
        }
        if not child.isLeaf {
            for j in t..<child.children.count {
                right.children.append(child.children(j));
            }
        }
        let medianKey = child.keys(t - 1);
        let medianValue = child.values(t - 1);

        // The child keeps the lower half.
        while child.keys.count > t - 1 {
            child.keys.popLast();
            child.values.popLast();
        }
        while child.children.count > t {
            child.children.popLast();
        }
        self.put(childIndex, child);

        let rightIndex = self.allocate(right);
        var node = self.take(parent);
        node.keys.insert(medianKey, at: i);
        node.values.insert(medianValue, at: i);
        node.children.insert(rightIndex, at: i + 1);
        self.put(parent, node);
    }

    /// Inserts a key known to be absent into the subtree at `start`,
    /// whose root is known not to be full. Splits each full child
    /// before descending into it, so a leaf always has room.
    mutating func insertNonFull(startingAt start: Int64, key: K, value: V) {
        var n = start;
        loop {
            let (_, i) = sortedNodeSearch(self.nodes(n), key);
            if self.nodes(n).isLeaf {
                var leaf = self.take(n);
                leaf.keys.insert(key, at: i);
                leaf.values.insert(value, at: i);
                self.put(n, leaf);
                return;
            }
            var childSlot = i;
            let child = self.nodes(n).children(i);
            if self.nodes(child).keys.count == sortedTreeMaxKeys() {
                self.splitChild(of: n, at: i);
                // The median now sits at keys(i); go right if we sort after it.
                if key > self.nodes(n).keys(i) { childSlot = i + 1; }
            }
            n = self.nodes(n).children(childSlot)
        }
    }

    // ========================================================================
    // REMOVE (Internal)
    // ========================================================================

    /// Removes a key known to be present, top-down. Before descending
    /// into a child it makes sure the child has at least `t` keys, so a
    /// removal never leaves a non-root node under the minimum.
    mutating func removeExisting(key: K) {
        let t = sortedTreeMinDegree();
        var target = key;
        var n = self.root;
        loop {
            let node = self.nodes(n);
            let (found, i) = sortedNodeSearch(node, target);

            if found and node.isLeaf {
                var leaf = self.take(n);
                leaf.keys.remove(at: i);
                leaf.values.remove(at: i);
                self.put(n, leaf);
                return;
            }

            if found {
                let left = node.children(i);
                let right = node.children(i + 1);
                if self.nodes(left).keys.count >= t {
                    // Replace with the predecessor, then remove that.
                    let replacement = self.maxEntry(below: left);
                    self.replaceEntry(in: n, at: i, with: replacement);
                    target = replacement.0;
                    n = left;
                } else if self.nodes(right).keys.count >= t {
                    // Replace with the successor, then remove that.
                    let replacement = self.minEntry(below: right);
                    self.replaceEntry(in: n, at: i, with: replacement);
                    target = replacement.0;
                    n = right;
                } else {
                    // Both neighbours are minimal: merge them around the
                    // key and remove it from the merged child.
                    self.mergeChildren(of: n, at: i);
                    n = left;
                }
                continue;
            }

            // Absent from this node; it lives in children(i). (A leaf
            // can't be reached here because the key is known present.)
            var slot = i;
            if self.nodes(node.children(i)).keys.count < t {
                slot = self.fillChild(of: n, at: i);
            }
            n = self.nodes(n).children(slot)
        }
    }

    /// Overwrites the entry at `keys(i)` of node `n`.
    mutating func replaceEntry(in n: Int64, at i: Int64, with entry: (K, V)) {
        var node = self.take(n);
        node.keys(i) = entry.0;
        node.values(i) = entry.1;
        self.put(n, node);
    }

    /// Brings `children(i)` of `parent` up to at least `t` keys by
    /// borrowing from a sibling or merging with one. Returns the slot
    /// the caller should descend into, which moves left by one when the
    /// child was merged into its left sibling.
    mutating func fillChild(of parent: Int64, at i: Int64) -> Int64 {
        let t = sortedTreeMinDegree();
        let node = self.nodes(parent);
        let lastSlot = node.children.count - 1;
        if i > 0 and self.nodes(node.children(i - 1)).keys.count >= t {
            self.rotateRight(of: parent, at: i - 1);
            return i
        }
        if i < lastSlot and self.nodes(node.children(i + 1)).keys.count >= t {
            self.rotateLeft(of: parent, at: i);
            return i
        }
        if i < lastSlot {
            self.mergeChildren(of: parent, at: i);
            return i
        }
        self.mergeChildren(of: parent, at: i - 1);
        i - 1
    }

    /// Moves one key from `children(i)` through the parent separator
    /// into the front of `children(i + 1)`.
    mutating func rotateRight(of parent: Int64, at i: Int64) {
        let leftIndex = self.nodes(parent).children(i);
        let rightIndex = self.nodes(parent).children(i + 1);
        var node = self.take(parent);
        var left = self.take(leftIndex);
        var right = self.take(rightIndex);

        right.keys.insert(node.keys(i), at: 0);
        right.values.insert(node.values(i), at: 0);
        node.keys(i) = left.keys.popLast().unwrap();
        node.values(i) = left.values.popLast().unwrap();
        if not left.isLeaf {
            right.children.insert(left.children.popLast().unwrap(), at: 0);
        }

        self.put(parent, node);
        self.put(leftIndex, left);
        self.put(rightIndex, right);
    }

    /// Moves one key from `children(i + 1)` through the parent separator
    /// onto the end of `children(i)`.
    mutating func rotateLeft(of parent: Int64, at i: Int64) {
        let leftIndex = self.nodes(parent).children(i);
        let rightIndex = self.nodes(parent).children(i + 1);
        var node = self.take(parent);
        var left = self.take(leftIndex);
        var right = self.take(rightIndex);

        left.keys.append(node.keys(i));
        left.values.append(node.values(i));
        node.keys(i) = right.keys.remove(at: 0);
        node.values(i) = right.values.remove(at: 0);
        if not right.isLeaf {
            left.children.append(right.children.remove(at: 0));
        }

        self.put(parent, node);
        self.put(leftIndex, left);
        self.put(rightIndex, right);
    }

    /// Merges `children(i + 1)` and the separator `keys(i)` into
    /// `children(i)`, then frees the right child.
    mutating func mergeChildren(of parent: Int64, at i: Int64) {
        let leftIndex = self.nodes(parent).children(i);
        let rightIndex = self.nodes(parent).children(i + 1);
        var node = self.take(parent);
        var left = self.take(leftIndex);
        let right = self.nodes(rightIndex);

        left.keys.append(node.keys.remove(at: i));
        left.values.append(node.values.remove(at: i));
        node.children.remove(at: i + 1);
        for j in 0..<right.keys.count {
            left.keys.append(right.keys(j));
            left.values.append(right.values(j));
        }
        for j in 0..<right.children.count {
            left.children.append(right.children(j));
        }

        self.put(parent, node);
        self.put(leftIndex, left);
        self.release(rightIndex);
    }
}

// ============================================================================
// CONDITIONAL CONFORMANCES
// ============================================================================

/// Two sorted dictionaries are equal when they hold equal keys mapped to
/// equal values. Since both iterate in key order, this is a lockstep
/// walk.
extend SortedDictionary[K, V]: Equatable where K: Comparable, V: Equatable {
    /// Returns `true` if both hold the same keys with equal values.
    ///
    /// # Examples
    ///
    /// ```
    /// let a: SortedDictionary[String, Int64] = ["a": 1, "b": 2];
    /// let b: SortedDictionary[String, Int64] = ["b": 2, "a": 1];
    /// a == b;  // true — insertion order doesn't matter
    /// ```
    public func isEqual(to other: SortedDictionary[K, V]) -> Bool {
        if self.count != other.count { return false; }
        var mine = self.iter();
        var theirs = other.iter();
        while let .Some(a) = mine.next() {
            guard let .Some(b) = theirs.next() else { return false; }
            let aKey: K = a.0;
            let aValue: V = a.1;
            if not aKey.isEqual(to: b.0) { return false; }
            if not aValue.isEqual(to: b.1) { return false; }
        }
        true
    }
}

/// Formats as `[k: v, ...]` in ascending key order.
extend SortedDictionary[K, V]: Formattable where K: Comparable, K: Formattable, V: Formattable {
    /// Writes `[k1: v1, k2: v2]` in key order; `[:]` when empty.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// "\(d)";  // "[a: 2, b: 1]"
    /// ```
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        if self.isEmpty {
            writer.append("[:]");
            return;
        }
        writer.append(char: '[');
        var first = true;
        var iter = self.iter();
        while let .Some(entry) = iter.next() {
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

/// `[k: v, ...]` literal syntax; entries are sorted as they are inserted.
extend SortedDictionary[K, V]: std.core._ExpressibleByDictionaryLiteral, std.core.ExpressibleByDictionaryLiteral, std.core.Defaultable where K: Comparable {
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
    /// Creates a sorted dictionary from a literal. A repeated key takes
    /// the last value.
    ///
    /// # Examples
    ///
    /// ```
    /// let d: SortedDictionary[String, Int64] = ["b": 1, "a": 2];
    /// d.keys;  // ["a", "b"]
    /// ```
    public init(dictionaryLiteral elements: LiteralSlice[(K, V)]) {
        self.init();
        var iter = elements.iter();
        while let .Some(pair) = iter.next() {
            self.insert(pair.0, pair.1);
        }
    }
}
