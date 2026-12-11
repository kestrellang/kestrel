// SlotMap: an arena that hands out stable keys and detects stale ones.

module containers.slotmap

/// A handle to a value in a `SlotMap`.
///
/// Keys are small `Copyable` values, so they can be stored anywhere,
/// including inside the values themselves, which is how trees and graphs
/// refer to their nodes without reference cycles. A key stops working
/// once its value is removed, even if the slot is later reused: the
/// generation no longer matches.
public struct SlotKey: Equatable, Hashable, Formattable {
    /// Slot position in the map.
    public let index: Int64
    /// Which use of that slot this key belongs to.
    public let generation: Int64

    init(index index: Int64, generation generation: Int64) {
        self.index = index;
        self.generation = generation;
    }

    public func isEqual(to other: SlotKey) -> Bool {
        self.index == other.index and self.generation == other.generation
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        self.index.hash(into: hasher);
        self.generation.hash(into: hasher);
    }

    /// Writes `SlotKey(index: 3, generation: 1)`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append("SlotKey(index: \(self.index), generation: \(self.generation))");
    }
}

/// One slot: a live value, or a free slot linked into the free list.
/// Both carry the slot's current generation.
enum Slot[T] {
    case Occupied(generation: Int64, value: T)
    case Vacant(generation: Int64, nextFree: Int64)
}

/// An arena that stores values and returns a `SlotKey` for each.
///
/// Insert, lookup and remove are O(1). Removed slots are reused, and each
/// reuse bumps the slot's generation, so a key to a removed value reads
/// as absent instead of silently reaching whatever took its place. This
/// makes `SlotMap` the usual backing store for trees, graphs, ECS-style
/// entity tables and anything else that needs stable handles without
/// shared ownership.
///
/// Iteration order is slot order, which is not insertion order once
/// slots are reused.
///
/// # Examples
///
/// ```
/// var nodes = SlotMap[String]();
/// let a = nodes.insert("root");
/// let b = nodes.insert("child");
/// nodes(a);                 // Some("root")
/// nodes.remove(a);          // Some("root")
/// nodes(a);                 // null: stale key
/// let c = nodes.insert("new");   // reuses a's slot with a new generation
/// nodes(a);                 // still null
/// ```
///
/// # Representation
///
/// `slots` holds every slot ever used. Vacant slots form a singly linked
/// free list through `nextFree`, starting at `freeHead` (`-1` when empty).
public struct SlotMap[T]: Iterable, Cloneable {
    type Item = (SlotKey, T)
    type TargetIterator = SlotMapIterator[T]

    var slots: Array[Slot[T]]
    var freeHead: Int64
    var size: Int64

    /// @name Empty
    /// Creates an empty slot map with no allocation.
    public init() {
        self.slots = Array[Slot[T]]();
        self.freeHead = -1;
        self.size = 0;
    }

    init(slots slots: Array[Slot[T]], freeHead freeHead: Int64, size size: Int64) {
        self.slots = slots;
        self.freeHead = freeHead;
        self.size = size;
    }

    /// The number of live values. O(1).
    public var count: Int64 { self.size }

    /// `true` when the map holds no values. O(1).
    public var isEmpty: Bool { self.size == 0 }

    // ========================================================================
    // ACCESS
    // ========================================================================

    /// @name Key
    /// The value for `key`, or `null` when the key is stale or foreign.
    ///
    /// Assigning `.Some(v)` replaces the value of a live key; assigning
    /// `.None` removes it. Assigning through a stale key does nothing:
    /// a slot map can't insert at a key it didn't hand out.
    public subscript(key: SlotKey) -> T? {
        get {
            guard let .Some(value) = self.valueAt(key) else { return .None; }
            .Some(value)
        }
        set {
            match newValue {
                .Some(value) => { self.replace(key, with: value); },
                .None => { self.remove(key); }
            }
        }
    }

    /// Returns `true` if `key` refers to a live value.
    public func contains(key: SlotKey) -> Bool {
        self.valueAt(key).isSome
    }

    /// Reads the live value for `key`, checking index and generation.
    func valueAt(key: SlotKey) -> T? {
        if key.index < 0 or key.index >= self.slots.count { return .None; }
        match self.slots(key.index) {
            .Occupied(generation, value) if generation == key.generation => .Some(value),
            _ => .None
        }
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Stores `value` and returns its key. Reuses a free slot when there
    /// is one. O(1) amortized.
    public mutating func insert(value: T) -> SlotKey {
        self.size = self.size + 1;
        if self.freeHead < 0 {
            self.slots.append(.Occupied(generation: 0, value: value));
            return SlotKey(index: self.slots.count - 1, generation: 0)
        }
        let index = self.freeHead;
        match self.slots(index) {
            .Vacant(generation, nextFree) => {
                self.freeHead = nextFree;
                self.slots(index) = .Occupied(generation: generation, value: value);
                SlotKey(index: index, generation: generation)
            },
            .Occupied(_, _) => fatalError("SlotMap: free list points at a live slot")
        }
    }

    /// Replaces the value for a live `key`, returning the old value, or
    /// `null` (and storing nothing) when the key is stale.
    public mutating func replace(key: SlotKey, with value: T) -> T? {
        guard let .Some(old) = self.valueAt(key) else { return .None; }
        self.slots(key.index) = .Occupied(generation: key.generation, value: value);
        .Some(old)
    }

    /// Removes the value for `key`, returning it, or `null` when the key
    /// is stale. The slot's generation moves on, so `key` and every copy
    /// of it stop working.
    public mutating func remove(key: SlotKey) -> T? {
        guard let .Some(old) = self.valueAt(key) else { return .None; }
        self.slots(key.index) = .Vacant(generation: key.generation + 1, nextFree: self.freeHead);
        self.freeHead = key.index;
        self.size = self.size - 1;
        .Some(old)
    }

    /// Removes every value. Outstanding keys all become stale.
    public mutating func clear() {
        for index in 0..<self.slots.count {
            if let .Some(key) = self.keyAt(index) { self.remove(key); }
        }
    }

    /// Keeps only the values for which `predicate` returns `true`.
    public mutating func retain(where predicate: (SlotKey, T) -> Bool) {
        for index in 0..<self.slots.count {
            guard let .Some(key) = self.keyAt(index) else { continue; }
            if not predicate(key, self.valueAt(key).unwrap()) { self.remove(key); }
        }
    }

    /// The live key for slot `index`, or `null` when it is vacant.
    func keyAt(index: Int64) -> SlotKey? {
        match self.slots(index) {
            .Occupied(generation, _) => .Some(SlotKey(index: index, generation: generation)),
            .Vacant(_, _) => .None
        }
    }

    // ========================================================================
    // ITERATION
    // ========================================================================

    /// Iterates `(key, value)` pairs in slot order.
    public func iter() -> SlotMapIterator[T] {
        SlotMapIterator(slots: self.slots)
    }

    /// Every live key, in slot order.
    public var keys: Array[SlotKey] {
        var result = Array[SlotKey](capacity: self.size);
        for index in 0..<self.slots.count {
            if let .Some(key) = self.keyAt(index) { result.append(key); }
        }
        result
    }

    public func clone() -> SlotMap[T] {
        SlotMap(slots: self.slots.clone(), freeHead: self.freeHead, size: self.size)
    }
}

/// Iterator over a `SlotMap`'s live `(key, value)` pairs in slot order.
/// Holds its own copy-on-write share of the slots.
public struct SlotMapIterator[T]: Iterator {
    type Item = (SlotKey, T)

    var slots: Array[Slot[T]]
    var index: Int64

    init(slots slots: Array[Slot[T]]) {
        self.slots = slots;
        self.index = 0;
    }

    public mutating func next() -> (SlotKey, T)? {
        while self.index < self.slots.count {
            let index = self.index;
            self.index = index + 1;
            match self.slots(index) {
                .Occupied(generation, value) => return .Some((SlotKey(index: index, generation: generation), value)),
                .Vacant(_, _) => {}
            }
        }
        .None
    }
}
