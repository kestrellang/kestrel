// Trie: a map from strings to values with fast prefix queries.

module containers.trie

/// One trie node: the value for the key that ends here, if any, and the
/// edges to its children sorted by byte.
struct TrieNode[V] {
    var children: Array[(UInt8, Int64)]
    var value: V?

    /// Lends the value, or `null` when no key ends here.
    func lendValue() -> Optional[&V] {
        self.value.asRef()
    }

    /// Lends the value mutably, or `null` when no key ends here.
    mutating func lendMutatingValue() -> Optional[&mutating V] {
        match self.value {
            .Some(&mutating value) => {
                let result: Optional[&mutating V] = .Some(value);
                result
            },
            .None => .None
        }
    }

    /// The child reached by `byte`, or `-1`.
    func child(byte: UInt8) -> Int64 {
        for edge in self.children {
            if edge.0 == byte { return edge.1; }
            if edge.0 > byte { return -1; }
        }
        return -1
    }
}

/// A map from `String` keys to values, organised by shared prefixes.
///
/// Lookup, insert and remove take time proportional to the key's length,
/// not to the number of keys. On top of the usual map operations it
/// answers prefix questions directly: every key starting with a prefix
/// (autocomplete), whether any key does, and the longest key that is a
/// prefix of some text (routing, tokenizing).
///
/// Keys are compared byte by byte as UTF-8, so iteration and the prefix
/// queries return keys in byte order, which for UTF-8 is code-point
/// order.
///
/// # Examples
///
/// ```
/// var routes = Trie[Int64]();
/// routes.insert("/", 1);
/// routes.insert("/users", 2);
/// routes.insert("/users/new", 3);
/// routes("/users");                        // Some(2)
/// routes.keys(withPrefix: "/users");       // ["/users", "/users/new"]
/// routes.longestPrefix(of: "/users/42");   // Some(("/users", 2))
/// routes.hasPrefix("/admin");              // false
/// ```
///
/// # Representation
///
/// `nodes(0)` is the root. Each node lists its children as `(byte,
/// node)` edges sorted by byte. A node exists only while some key passes
/// through it: `remove` prunes empty branches and keeps their slots in
/// `freeNodes` for reuse.
public struct Trie[V]: Iterable, Cloneable {
    type Item = (String, V)
    type TargetIterator = ArrayIterator[(String, V)]

    var nodes: Array[TrieNode[V]]
    var freeNodes: Array[Int64]
    var size: Int64

    /// @name Empty
    /// Creates an empty trie.
    public init() {
        self.nodes = Array[TrieNode[V]]();
        self.nodes.append(TrieNode(children: Array[(UInt8, Int64)](), value: .None));
        self.freeNodes = Array[Int64]();
        self.size = 0;
    }

    /// @name From Pairs
    /// Creates a trie from `(key, value)` pairs. A repeated key takes the
    /// last value.
    public init[I](from pairs: I) where I: Iterable, I: not Static, I.Item = (String, V) {
        self.init();
        var iter = pairs.iter();
        while let .Some(pair) = iter.next() {
            let _ = self.insert(pair.0, pair.1);
        }
    }

    init(nodes nodes: Array[TrieNode[V]], freeNodes freeNodes: Array[Int64], size size: Int64) {
        self.nodes = nodes;
        self.freeNodes = freeNodes;
        self.size = size;
    }

    /// The number of keys. O(1).
    public var count: Int64 { self.size }

    /// `true` when the trie has no keys. O(1).
    public var isEmpty: Bool { self.size == 0 }

    // ========================================================================
    // LOOKUP
    // ========================================================================

    /// @name Key
    /// The value for `key`, or `null`.
    ///
    /// Bind with `&mutating` to change it in place. Assigning `.Some(v)`
    /// inserts or replaces; assigning `null` removes.
    public subscript(key: String)? -> V {
        ref {
            let node = self.find(key);
            if node < 0 { return null; }
            self.nodes(node).lendValue()
        }
        mutating ref {
            let node = self.find(key);
            if node < 0 { return null; }
            self.nodes(node).lendMutatingValue()
        }
        set {
            match newValue {
                .Some(value) => { let _ = self.insert(key, value); },
                .None => { let _ = self.remove(key); },
            }
        }
    }

    /// Returns `true` if `key` is in the trie.
    public func contains(key: String) -> Bool {
        let node = self.find(key);
        node >= 0 and self.nodes(node).value.isSome
    }

    /// Returns `true` if some key starts with `prefix`. Every key starts
    /// with the empty prefix, so that is `true` unless the trie is empty.
    public func hasPrefix(prefix: String) -> Bool {
        if self.size == 0 { return false; }
        self.find(prefix) >= 0
    }

    /// Every key that starts with `prefix`, in byte order. Pass `""` for
    /// every key.
    public func keys(withPrefix prefix: String) -> Array[String] {
        var result = Array[String]();
        for entry in self.entries(withPrefix: prefix) {
            result.append(entry.0);
        }
        result
    }

    /// Every `(key, value)` pair whose key starts with `prefix`, in byte
    /// order.
    public func entries(withPrefix prefix: String) -> Array[(String, V)] {
        var result = Array[(String, V)]();
        let node = self.find(prefix);
        if node < 0 { return result; }
        var path = prefix.asSlice().toBytes();
        self.collect(node, path, result);
        result
    }

    /// The longest key that `text` starts with, and its value, or `null`
    /// when no key is a prefix of `text`.
    public func longestPrefix(of text: String) -> (String, V)? {
        var node: Int64 = 0;
        var bestLength: Int64 = -1;
        var length: Int64 = 0;
        if self.nodes(0).value.isSome { bestLength = 0; }
        for byte in text.bytes {
            node = self.nodes(node).child(byte);
            if node < 0 { break; }
            length = length + 1;
            if self.nodes(node).value.isSome { bestLength = length; }
        }
        if bestLength < 0 { return .None; }
        let key = text.asSlice().subslice(from: 0, to: bestLength).toOwned();
        let value = self.find(key);
        .Some((key, self.nodes(value).value.unwrap()))
    }

    /// The node `key` leads to, or `-1` when no key passes through it.
    func find(key: String) -> Int64 {
        var node: Int64 = 0;
        for byte in key.bytes {
            node = self.nodes(node).child(byte);
            if node < 0 { return -1; }
        }
        node
    }

    /// Appends the entries under `node` to `result` in byte order. `path`
    /// holds the bytes that lead to `node`.
    func collect(node: Int64, mutating path: Array[UInt8], mutating result: Array[(String, V)]) {
        let current = self.nodes(node);
        if let .Some(value) = current.value {
            result.append((String(fromUtf8Unchecked: path.asSlice()), value));
        }
        for edge in current.children {
            path.append(edge.0);
            self.collect(edge.1, path, result);
            let _ = path.popLast();
        }
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Stores `value` under `key`, returning the value it replaces.
    public mutating func insert(key: String, value: V) -> V? {
        var node: Int64 = 0;
        for byte in key.bytes {
            let next = self.nodes(node).child(byte);
            node = if next >= 0 { next } else { self.addChild(of: node, byte) };
        }
        let old = self.nodes(node).value;
        self.nodes(node).value = .Some(value);
        if old.isNone { self.size = self.size + 1; }
        old
    }

    /// Removes `key`, returning its value, or `null` when absent. Prunes
    /// the branch nodes no other key uses.
    public mutating func remove(key: String) -> V? {
        var path = Array[Int64]();
        var node: Int64 = 0;
        path.append(0);
        for byte in key.bytes {
            node = self.nodes(node).child(byte);
            if node < 0 { return .None; }
            path.append(node);
        }
        let old = self.nodes(node).value;
        if old.isNone { return .None; }
        self.nodes(node).value = .None;
        self.size = self.size - 1;
        self.prune(path, key.asSlice().toBytes());
        old
    }

    /// Frees the empty nodes at the end of `path`, the nodes `bytes`
    /// leads through from the root.
    mutating func prune(path: Array[Int64], bytes: Array[UInt8]) {
        var depth = path.count - 1;
        while depth > 0 {
            let node = path(depth);
            let current = self.nodes(node);
            if current.value.isSome or not current.children.isEmpty { return; }
            self.removeEdge(from: path(depth - 1), bytes(depth - 1));
            self.nodes(node) = TrieNode(children: Array[(UInt8, Int64)](), value: .None);
            self.freeNodes.append(node);
            depth = depth - 1;
        }
    }

    /// Adds an empty child of `parent` reached by `byte` and returns it.
    mutating func addChild(of parent: Int64, byte: UInt8) -> Int64 {
        let empty = TrieNode(children: Array[(UInt8, Int64)](), value: .None);
        var child: Int64 = 0;
        if let .Some(slot) = self.freeNodes.popLast() {
            self.nodes(slot) = empty;
            child = slot;
        } else {
            self.nodes.append(empty);
            child = self.nodes.count - 1;
        }
        let children = self.nodes(parent).children;
        var at = children.count;
        for (i, edge) in children.iter().enumerate() {
            if edge.0 > byte { at = i; break; }
        }
        self.nodes(parent).children.insert((byte, child), at: at);
        child
    }

    /// Removes the edge for `byte` from `parent`.
    mutating func removeEdge(from parent: Int64, byte: UInt8) {
        let children = self.nodes(parent).children;
        for (i, edge) in children.iter().enumerate() {
            if edge.0 == byte {
                let _ = self.nodes(parent).children.remove(at: i);
                return;
            }
        }
    }

    /// Removes every key.
    public mutating func clear() {
        self.nodes = Array[TrieNode[V]]();
        self.nodes.append(TrieNode(children: Array[(UInt8, Int64)](), value: .None));
        self.freeNodes = Array[Int64]();
        self.size = 0;
    }

    // ========================================================================
    // ITERATION
    // ========================================================================

    /// Iterates `(key, value)` pairs in byte order. Builds the pairs up
    /// front, so it is O(total key length).
    public func iter() -> ArrayIterator[(String, V)] {
        self.entries(withPrefix: "").iter()
    }

    public func clone() -> Trie[V] {
        Trie(nodes: self.nodes.clone(), freeNodes: self.freeNodes.clone(), size: self.size)
    }
}

/// Two tries are equal when they hold the same keys with equal values.
extend Trie[V]: Equatable where V: Equatable {
    public func isEqual(to other: Trie[V]) -> Bool {
        if self.size != other.size { return false; }
        for entry in self.entries(withPrefix: "") {
            let node = other.find(entry.0);
            if node < 0 { return false; }
            let theirNode = other.nodes(node);
            guard let .Some(theirs) = theirNode.value else { return false; }
            if not (theirs == entry.1) { return false; }
        }
        true
    }
}

extend Trie[V]: Formattable where V: Formattable {
    /// Writes `{"a": 1, "ab": 2}` in byte order.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(char: '{');
        var first = true;
        for entry in self.entries(withPrefix: "") {
            if not first { writer.append(", "); }
            first = false;
            writer.append("\"\(entry.0)\": ");
            entry.1.format(into: writer, options);
        }
        writer.append(char: '}')
    }
}
