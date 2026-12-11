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

/// One slot. A live slot holds `.Some(value)`; a vacant one holds
/// `.None` and links to the next vacant slot through `nextFree`. Both
/// carry the slot's current generation.
struct Slot[T] {
    var generation: Int64
    var value: T?
    var nextFree: Int64

    /// Lends the value, or `null` when the slot is vacant.
    func lendValue() -> Optional[&T] {
        self.value.asRef()
    }

    /// Lends the value mutably, or `null` when the slot is vacant.
    mutating func lendMutatingValue() -> Optional[&mutating T] {
        match self.value {
            .Some(&mutating value) => {
                let result: Optional[&mutating T] = .Some(value);
                result
            },
            .None => .None
        }
    }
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
/// if let .Some(&mutating name) = nodes(b) { name = name + "!"; }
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

    /// @name Capacity
    /// Creates an empty slot map with room for `capacity` values.
    public init(capacity capacity: Int64) {
        self.slots = Array[Slot[T]](capacity: capacity);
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
    /// Bind with `&mutating` to change the value in place:
    /// `if let .Some(&mutating v) = map(key) { v = v + 1; }`.
    ///
    /// Assigning `.Some(v)` replaces the value of a live key; assigning
    /// `null` removes it. Assigning through a stale key does nothing:
    /// a slot map can't insert at a key it didn't hand out.
    public subscript(key: SlotKey)? -> T {
        ref {
            if not self.isLive(key) { return null; }
            self.slots(key.index).lendValue()
        }
        mutating ref {
            if not self.isLive(key) { return null; }
            self.slots(key.index).lendMutatingValue()
        }
        set {
            match newValue {
                .Some(value) => { let _ = self.replace(key, with: value); },
                .None => { let _ = self.remove(key); },
            }
        }
    }

    /// Returns `true` if `key` refers to a live value.
    public func contains(key: SlotKey) -> Bool {
        self.isLive(key)
    }

    /// `true` when `key` is in range, its slot is occupied and the
    /// generations match.
    func isLive(key: SlotKey) -> Bool {
        if key.index < 0 or key.index >= self.slots.count { return false; }
        let slot = self.slots(key.index);
        slot.generation == key.generation and slot.value.isSome
    }

    /// A copy of the live value for `key`.
    func valueAt(key: SlotKey) -> T? {
        if not self.isLive(key) { return .None; }
        self.slots(key.index).value
    }

    /// The live key for slot `index`, or `null` when it is vacant.
    func keyAt(index: Int64) -> SlotKey? {
        let slot = self.slots(index);
        if slot.value.isNone { return .None; }
        .Some(SlotKey(index: index, generation: slot.generation))
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Stores `value` and returns its key. Reuses a free slot when there
    /// is one. O(1) amortized.
    public mutating func insert(value: T) -> SlotKey {
        let key = self.nextKey();
        self.place(value, at: key);
        key
    }

    /// Stores the value `build` makes from its own key, and returns that
    /// key. Use it for values that refer to themselves, such as a node
    /// that records its own handle.
    public mutating func insert(with build: (SlotKey) -> T) -> SlotKey {
        let key = self.nextKey();
        self.place(build(key), at: key);
        key
    }

    /// The key the next `insert` will return.
    func nextKey() -> SlotKey {
        if self.freeHead < 0 { return SlotKey(index: self.slots.count, generation: 0); }
        SlotKey(index: self.freeHead, generation: self.slots(self.freeHead).generation)
    }

    /// Fills the slot `nextKey()` named with `value`.
    mutating func place(value: T, at key: SlotKey) {
        self.size = self.size + 1;
        if key.index == self.slots.count {
            self.slots.append(Slot(generation: 0, value: .Some(value), nextFree: -1));
            return;
        }
        self.freeHead = self.slots(key.index).nextFree;
        self.slots(key.index) = Slot(generation: key.generation, value: .Some(value), nextFree: -1);
    }

    /// Replaces the value for a live `key`, returning the old value, or
    /// `null` (and storing nothing) when the key is stale.
    public mutating func replace(key: SlotKey, with value: T) -> T? {
        guard let .Some(old) = self.valueAt(key) else { return .None; }
        self.slots(key.index).value = .Some(value);
        .Some(old)
    }

    /// Removes the value for `key`, returning it, or `null` when the key
    /// is stale. The slot's generation moves on, so `key` and every copy
    /// of it stop working.
    public mutating func remove(key: SlotKey) -> T? {
        guard let .Some(old) = self.valueAt(key) else { return .None; }
        self.slots(key.index) = Slot(generation: key.generation + 1, value: .None, nextFree: self.freeHead);
        self.freeHead = key.index;
        self.size = self.size - 1;
        .Some(old)
    }

    /// Removes every value. Outstanding keys all become stale. Keeps the
    /// slots, so the map refills without allocating.
    public mutating func clear() {
        for index in 0..<self.slots.count {
            if let .Some(key) = self.keyAt(index) { let _ = self.remove(key); }
        }
    }

    /// Removes every value and returns them as `(key, value)` pairs in
    /// slot order. The returned keys are already stale.
    public mutating func drain() -> SlotMapIterator[T] {
        let iterator = self.iter();
        self.clear();
        iterator
    }

    /// Keeps only the values for which `predicate` returns `true`.
    public mutating func retain(where predicate: (SlotKey, T) -> Bool) {
        for index in 0..<self.slots.count {
            guard let .Some(key) = self.keyAt(index) else { continue; }
            if not predicate(key, self.valueAt(key).unwrap()) { let _ = self.remove(key); }
        }
    }

    /// Makes room for at least `additional` more values without
    /// allocating. Free slots count towards the room.
    public mutating func reserveCapacity(additional additional: Int64) {
        let free = self.slots.count - self.size;
        if additional <= free { return; }
        self.slots.reserveCapacity(self.slots.count + additional - free);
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

    /// Every live value, in slot order.
    public var values: Array[T] {
        var result = Array[T](capacity: self.size);
        for index in 0..<self.slots.count {
            let slot = self.slots(index);
            if let .Some(value) = slot.value { result.append(value); }
        }
        result
    }

    public func clone() -> SlotMap[T] {
        SlotMap(slots: self.slots.clone(), freeHead: self.freeHead, size: self.size)
    }
}

/// Two slot maps are equal when they hold the same values under the same
/// keys. Free-list order and vacant slots don't matter.
extend SlotMap[T]: Equatable where T: Equatable {
    public func isEqual(to other: SlotMap[T]) -> Bool {
        if self.size != other.size { return false; }
        for index in 0..<self.slots.count {
            guard let .Some(key) = self.keyAt(index) else { continue; }
            guard let .Some(theirs) = other.valueAt(key) else { return false; }
            if not (self.valueAt(key).unwrap() == theirs) { return false; }
        }
        true
    }
}

extend SlotMap[T]: Formattable where T: Formattable {
    /// Writes `{SlotKey(index: 0, generation: 0): a, ...}` in slot order.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(char: '{');
        var first = true;
        for index in 0..<self.slots.count {
            guard let .Some(key) = self.keyAt(index) else { continue; }
            if not first { writer.append(", "); }
            first = false;
            key.format(into: writer, options);
            writer.append(": ");
            self.valueAt(key).unwrap().format(into: writer, options)
        }
        writer.append(char: '}')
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
            let slot = self.slots(index);
            if let .Some(value) = slot.value {
                return .Some((SlotKey(index: index, generation: slot.generation), value));
            }
        }
        .None
    }
}

// ============================================================================
// SECONDARY MAP
// ============================================================================

/// Extra data attached to the keys of a `SlotMap`.
///
/// A secondary map stores a value per `SlotKey` without owning the keys:
/// keys come from a primary `SlotMap`, and the secondary map holds side
/// tables for them, such as positions next to names or a cache next to
/// a scene graph. It is indexed by slot like the primary map, so lookups
/// are O(1). A value stored under a key that has since gone stale reads
/// as absent, and inserting under a newer key for the same slot replaces
/// it.
///
/// # Examples
///
/// ```
/// var names = SlotMap[String]();
/// var ages = SecondaryMap[Int64]();
/// let a = names.insert("ada");
/// ages.insert(a, 36);
/// ages(a);                  // Some(36)
/// names.remove(a);
/// let b = names.insert("bob");   // reuses a's slot
/// ages(b);                  // null: the stored age belongs to a
/// ```
public struct SecondaryMap[T]: Iterable, Cloneable {
    type Item = (SlotKey, T)
    type TargetIterator = SlotMapIterator[T]

    var slots: Array[Slot[T]]
    var size: Int64

    /// @name Empty
    /// Creates an empty secondary map with no allocation.
    public init() {
        self.slots = Array[Slot[T]]();
        self.size = 0;
    }

    init(slots slots: Array[Slot[T]], size size: Int64) {
        self.slots = slots;
        self.size = size;
    }

    /// The number of stored values. O(1).
    public var count: Int64 { self.size }

    /// `true` when the map holds no values. O(1).
    public var isEmpty: Bool { self.size == 0 }

    /// @name Key
    /// The value stored for `key`, or `null` when there is none or it was
    /// stored under another generation of the slot.
    ///
    /// Assigning `.Some(v)` inserts or replaces; assigning `null` removes.
    public subscript(key: SlotKey)? -> T {
        ref {
            if not self.isLive(key) { return null; }
            self.slots(key.index).lendValue()
        }
        mutating ref {
            if not self.isLive(key) { return null; }
            self.slots(key.index).lendMutatingValue()
        }
        set {
            match newValue {
                .Some(value) => { let _ = self.insert(key, value); },
                .None => { let _ = self.remove(key); },
            }
        }
    }

    /// Returns `true` if a value is stored for exactly `key`.
    public func contains(key: SlotKey) -> Bool {
        self.isLive(key)
    }

    func isLive(key: SlotKey) -> Bool {
        if key.index < 0 or key.index >= self.slots.count { return false; }
        let slot = self.slots(key.index);
        slot.generation == key.generation and slot.value.isSome
    }

    /// Stores `value` for `key`, returning the value it replaces. A value
    /// left by an older generation of the slot is dropped, not returned.
    /// Inserting under a key older than the stored one does nothing and
    /// returns `null`: that key is already stale.
    public mutating func insert(key: SlotKey, value: T) -> T? {
        while self.slots.count <= key.index {
            self.slots.append(Slot(generation: 0, value: .None, nextFree: -1));
        }
        let slot = self.slots(key.index);
        if slot.value.isSome and slot.generation > key.generation { return .None; }
        let previous: T? = if slot.generation == key.generation { slot.value } else { .None };
        if slot.value.isNone { self.size = self.size + 1; }
        self.slots(key.index) = Slot(generation: key.generation, value: .Some(value), nextFree: -1);
        previous
    }

    /// Removes the value stored for `key`, returning it, or `null` when
    /// none is stored for exactly that key.
    public mutating func remove(key: SlotKey) -> T? {
        if not self.isLive(key) { return .None; }
        let old = self.slots(key.index).value;
        self.slots(key.index).value = .None;
        self.size = self.size - 1;
        old
    }

    /// Removes every value. Keeps the slots.
    public mutating func clear() {
        for index in 0..<self.slots.count {
            self.slots(index).value = .None;
        }
        self.size = 0;
    }

    /// Keeps only the values for which `predicate` returns `true`.
    public mutating func retain(where predicate: (SlotKey, T) -> Bool) {
        for index in 0..<self.slots.count {
            let slot = self.slots(index);
            guard let .Some(value) = slot.value else { continue; }
            if not predicate(SlotKey(index: index, generation: slot.generation), value) {
                self.slots(index).value = .None;
                self.size = self.size - 1;
            }
        }
    }

    /// Iterates `(key, value)` pairs in slot order.
    public func iter() -> SlotMapIterator[T] {
        SlotMapIterator(slots: self.slots)
    }

    public func clone() -> SecondaryMap[T] {
        SecondaryMap(slots: self.slots.clone(), size: self.size)
    }
}
