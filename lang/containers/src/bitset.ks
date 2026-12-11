// BitSet: a set of small non-negative integers stored one bit each.

module containers.bitset

/// Bits per storage word.
func wordBits() -> Int64 { 64 }

/// A set of non-negative `Int64`s, stored as one bit per possible member.
///
/// Membership, insert and remove are O(1). Set algebra works a word (64
/// members) at a time, so it is far faster than `Set[Int64]` for dense
/// sets of small integers: visited flags, adjacency rows, feature masks.
/// Memory is proportional to the largest member, not the count, so it is
/// the wrong choice for a few large values.
///
/// Iteration and formatting are in ascending order.
///
/// # Examples
///
/// ```
/// var seen: BitSet = [3, 64, 1];
/// seen.insert(10);       // true
/// seen.contains(64);     // true
/// seen.count;            // 4
/// "\(seen)";             // "{1, 3, 10, 64}"
/// ```
///
/// # Representation
///
/// `words(w)` holds members `64 * w ..< 64 * (w + 1)`, bit `i % 64` for
/// member `i`. Trailing zero words may exist; equality ignores them.
public struct BitSet: Iterable, Cloneable, Equatable, Formattable {
    type Item = Int64
    type TargetIterator = BitSetIterator

    var words: Array[UInt64]

    // ========================================================================
    // CONSTRUCTORS
    // ========================================================================

    /// @name Empty
    /// Creates an empty bit set with no allocation.
    public init() {
        self.words = Array[UInt64]();
    }

    /// @name With Capacity
    /// Creates an empty bit set with room for members `0..<capacity`
    /// before it has to grow.
    public init(capacity capacity: Int64) {
        self.words = Array[UInt64]();
        self.reserveWords(wordCount(for: capacity));
    }

    /// @name From Members
    /// Creates a bit set holding every member an iterable produces.
    ///
    /// # Errors
    ///
    /// Panics on a negative member.
    public init[I](from members: I) where I: Iterable, I: not Static, I.Item = Int64 {
        self.init();
        var iter = members.iter();
        while let .Some(member) = iter.next() {
            self.insert(member);
        }
    }

    init(words words: Array[UInt64]) {
        self.words = words;
    }

    // ========================================================================
    // PROPERTIES
    // ========================================================================

    /// The number of members. O(n / 64).
    public var count: Int64 {
        var total: Int64 = 0;
        for word in self.words.iter() {
            total = total + word.countOnes
        }
        total
    }

    /// `true` when the set has no members. O(n / 64).
    public var isEmpty: Bool {
        for word in self.words.iter() {
            if word != 0 { return false; }
        }
        true
    }

    /// The smallest member, or `null` when empty.
    public var first: Int64? {
        for w in 0..<self.words.count {
            let word = self.words(w);
            if word != 0 { return .Some(w * wordBits() + word.trailingZeros) }
        }
        .None
    }

    /// The largest member, or `null` when empty.
    public var last: Int64? {
        var w = self.words.count - 1;
        while w >= 0 {
            let word = self.words(w);
            if word != 0 { return .Some(w * wordBits() + wordBits() - 1 - word.leadingZeros) }
            w = w - 1
        }
        .None
    }

    // ========================================================================
    // MEMBERSHIP
    // ========================================================================

    /// Returns `true` if `member` is in the set. Negative values never are.
    public func contains(member: Int64) -> Bool {
        if member < 0 { return false; }
        let w = member / wordBits();
        if w >= self.words.count { return false; }
        (self.words(w) & bitMask(member)) != 0
    }

    /// Adds `member`, returning `true` if it was not already present.
    ///
    /// # Errors
    ///
    /// Panics when `member` is negative.
    public mutating func insert(member: Int64) -> Bool {
        if member < 0 { fatalError("BitSet.insert: negative member"); }
        let w = member / wordBits();
        self.reserveWords(w + 1);
        let mask = bitMask(member);
        let word = self.words(w);
        if (word & mask) != 0 { return false; }
        self.words(w) = word | mask;
        true
    }

    /// Removes `member`, returning `true` if it was present.
    public mutating func remove(member: Int64) -> Bool {
        if not self.contains(member) { return false; }
        let w = member / wordBits();
        self.words(w) = self.words(w) & !bitMask(member);
        true
    }

    /// Removes every member and frees the storage.
    public mutating func clear() {
        self.words = Array[UInt64]();
    }

    // ========================================================================
    // SET ALGEBRA
    // ========================================================================

    /// Adds every member of `other`.
    public mutating func formUnion(other: BitSet) {
        self.reserveWords(other.words.count);
        for w in 0..<other.words.count {
            self.words(w) = self.words(w) | other.words(w);
        }
    }

    /// Keeps only the members also in `other`.
    public mutating func formIntersection(other: BitSet) {
        for w in 0..<self.words.count {
            let theirs: UInt64 = if w < other.words.count { other.words(w) } else { 0 };
            self.words(w) = self.words(w) & theirs;
        }
    }

    /// Removes every member of `other`.
    public mutating func formDifference(other: BitSet) {
        let shared = minInt(self.words.count, other.words.count);
        for w in 0..<shared {
            self.words(w) = self.words(w) & !other.words(w);
        }
    }

    /// Keeps the members in exactly one of the two sets.
    public mutating func formSymmetricDifference(other: BitSet) {
        self.reserveWords(other.words.count);
        for w in 0..<other.words.count {
            self.words(w) = self.words(w) ^ other.words(w);
        }
    }

    /// Returns the members in either set.
    public func union(other: BitSet) -> BitSet {
        var result = self.clone();
        result.formUnion(other);
        result
    }

    /// Returns the members in both sets.
    public func intersection(other: BitSet) -> BitSet {
        var result = self.clone();
        result.formIntersection(other);
        result
    }

    /// Returns the members of `self` that are not in `other`.
    public func difference(other: BitSet) -> BitSet {
        var result = self.clone();
        result.formDifference(other);
        result
    }

    /// Returns the members in exactly one of the two sets.
    public func symmetricDifference(other: BitSet) -> BitSet {
        var result = self.clone();
        result.formSymmetricDifference(other);
        result
    }

    /// Returns `true` if every member of `self` is in `other`.
    public func isSubset(of other: BitSet) -> Bool {
        for w in 0..<self.words.count {
            let theirs: UInt64 = if w < other.words.count { other.words(w) } else { 0 };
            if (self.words(w) & !theirs) != 0 { return false; }
        }
        true
    }

    /// Returns `true` if the sets share no members.
    public func isDisjoint(with other: BitSet) -> Bool {
        let shared = minInt(self.words.count, other.words.count);
        for w in 0..<shared {
            if (self.words(w) & other.words(w)) != 0 { return false; }
        }
        true
    }

    // ========================================================================
    // ITERATION
    // ========================================================================

    /// Iterates the members in ascending order.
    public func iter() -> BitSetIterator {
        BitSetIterator(words: self.words)
    }

    /// Returns the members as an ascending array.
    public func toArray() -> Array[Int64] {
        var result = Array[Int64]();
        var iter = self.iter();
        while let .Some(member) = iter.next() {
            result.append(member)
        }
        result
    }

    // ========================================================================
    // CONFORMANCES
    // ========================================================================

    public func clone() -> BitSet {
        BitSet(words: self.words.clone())
    }

    /// Two bit sets are equal when they hold the same members, however
    /// much storage each has grown.
    public func isEqual(to other: BitSet) -> Bool {
        let longest = maxInt(self.words.count, other.words.count);
        for w in 0..<longest {
            let mine: UInt64 = if w < self.words.count { self.words(w) } else { 0 };
            let theirs: UInt64 = if w < other.words.count { other.words(w) } else { 0 };
            if mine != theirs { return false; }
        }
        true
    }

    /// Writes `{a, b, c}` in ascending order; `{}` when empty.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(char: '{');
        var first = true;
        var iter = self.iter();
        while let .Some(member) = iter.next() {
            if not first { writer.append(", "); }
            first = false;
            member.format(into: writer, options)
        }
        writer.append(char: '}')
    }

    /// Grows `words` with zero words until it has at least `count`.
    mutating func reserveWords(count: Int64) {
        while self.words.count < count {
            self.words.append(0)
        }
    }
}

/// `[1, 5, 9]` literal syntax, selected by a `BitSet` annotation.
extend BitSet: ExpressibleByArrayLiteral {
    type Element = Int64

    public init(consuming _arrayLiteralPointer _arrayLiteralPointer: lang.ptr[Int64], consuming _arrayLiteralCount _arrayLiteralCount: lang.i64) {
        self.init(arrayLiteral: LiteralSlice(pointer: _arrayLiteralPointer, count: _arrayLiteralCount))
    }

    /// Creates a bit set from a literal. Panics on a negative member.
    public init(arrayLiteral elements: LiteralSlice[Int64]) {
        self.init();
        var iter = elements.iter();
        while let .Some(member) = iter.next() {
            self.insert(member);
        }
    }
}

// ============================================================================
// ITERATOR
// ============================================================================

/// Iterator over a `BitSet`'s members in ascending order. Holds its own
/// copy-on-write share of the words, so mutating the set while iterating
/// is safe.
public struct BitSetIterator: Iterator {
    type Item = Int64

    var words: Array[UInt64]
    /// Index of the word being drained.
    var wordIndex: Int64
    /// Bits of `words(wordIndex)` not yet yielded.
    var remaining: UInt64

    init(words words: Array[UInt64]) {
        self.words = words;
        self.wordIndex = 0;
        self.remaining = if words.isEmpty { 0 } else { words(0) };
    }

    public mutating func next() -> Int64? {
        while self.remaining == 0 {
            self.wordIndex = self.wordIndex + 1;
            if self.wordIndex >= self.words.count { return .None; }
            self.remaining = self.words(self.wordIndex);
        }
        let bit = self.remaining.trailingZeros;
        // Clear the lowest set bit.
        self.remaining = self.remaining & (self.remaining - 1);
        .Some(self.wordIndex * wordBits() + bit)
    }
}

// ============================================================================
// HELPERS
// ============================================================================

/// The single-bit mask for `member` within its word.
func bitMask(member: Int64) -> UInt64 {
    let one: UInt64 = 1;
    one << (member % wordBits())
}

/// Words needed to hold members `0..<bits`.
func wordCount(for bits: Int64) -> Int64 {
    if bits <= 0 { return 0; }
    (bits + wordBits() - 1) / wordBits()
}

func minInt(a: Int64, b: Int64) -> Int64 { if a < b { a } else { b } }

func maxInt(a: Int64, b: Int64) -> Int64 { if a > b { a } else { b } }
