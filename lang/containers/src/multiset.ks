// Multiset: a set that counts how many times each element appears.

module containers.multiset

/// A collection of elements where each element can appear more than once,
/// stored as a count per distinct element. Also called a bag or a counter.
///
/// Insert, remove and `occurrences(of:)` are O(1) on average. `count` is
/// the total number of elements, duplicates included; `distinctCount` is
/// the number of different ones. Iteration yields each distinct element
/// once with its count, in hash order.
///
/// `H` picks the hasher, as in `Dictionary`.
///
/// # Examples
///
/// ```
/// var words: Multiset[String] = ["a", "b", "a", "c", "a"];
/// words.occurrences(of: "a");   // 3
/// words.count;                  // 5
/// words.distinctCount;          // 3
/// words.remove("a");            // true; "a" now appears twice
/// words.mostCommon(1);          // [("a", 2)]
/// ```
///
/// # Representation
///
/// `counts` maps each distinct element to a positive count; elements
/// whose count drops to zero are removed. `total` caches the sum.
public struct Multiset[T, H = DefaultHasher]: Iterable, Cloneable where T: Hashable, H: Hasher, H: Defaultable {
    type Item = (T, Int64)
    type TargetIterator = DictionaryIterator[T, Int64, GlobalAllocator]

    var counts: Dictionary[T, Int64, H]
    var total: Int64

    /// @name Empty
    /// Creates an empty multiset with no allocation.
    public init() {
        self.counts = Dictionary[T, Int64, H]();
        self.total = 0;
    }

    /// @name From Elements
    /// Creates a multiset holding every element an iterable produces,
    /// counting repeats.
    public init[I](from elements: I) where I: Iterable, I: not Static, I.Item = T {
        self.init();
        var iter = elements.iter();
        while let .Some(element) = iter.next() {
            self.insert(element);
        }
    }

    init(counts counts: Dictionary[T, Int64, H], total total: Int64) {
        self.counts = counts;
        self.total = total;
    }

    // ========================================================================
    // PROPERTIES
    // ========================================================================

    /// The number of elements, counting duplicates. O(1).
    public var count: Int64 { self.total }

    /// The number of different elements. O(1).
    public var distinctCount: Int64 { self.counts.count }

    /// `true` when the multiset has no elements. O(1).
    public var isEmpty: Bool { self.total == 0 }

    /// Each different element once, in hash order.
    public var distinctElements: Array[T] {
        var result = Array[T](capacity: self.counts.count);
        for (element, _) in self.counts {
            result.append(element);
        }
        result
    }

    // ========================================================================
    // LOOKUP
    // ========================================================================

    /// How many times `element` appears; `0` when absent.
    public func occurrences(of element: T) -> Int64 {
        guard let .Some(n) = self.counts(element) else { return 0; }
        n
    }

    /// Returns `true` if `element` appears at least once.
    public func contains(element: T) -> Bool {
        self.counts.contains(element)
    }

    /// The `limit` elements with the highest counts, highest first. Ties
    /// come out in no particular order. A negative `limit` means all.
    public func mostCommon(limit: Int64) -> Array[(T, Int64)] {
        var entries = Array[(T, Int64)](capacity: self.counts.count);
        for entry in self.counts {
            entries.append(entry);
        }
        entries.sort(by: { (a, b) in a.1 > b.1 });
        if limit < 0 or limit >= entries.count { return entries; }
        var result = Array[(T, Int64)](capacity: limit);
        for i in 0..<limit {
            result.append(entries(i));
        }
        result
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Adds one `element`, returning its new count.
    public mutating func insert(element: T) -> Int64 {
        self.insert(element, times: 1)
    }

    /// Adds `times` copies of `element`, returning its new count.
    ///
    /// # Errors
    ///
    /// Panics when `times` is negative.
    public mutating func insert(element: T, times times: Int64) -> Int64 {
        if times < 0 { fatalError("Multiset.insert(_:times:): negative count"); }
        let current = self.occurrences(of: element);
        if times == 0 { return current; }
        let updated = current + times;
        self.counts.insert(element, updated);
        self.total = self.total + times;
        updated
    }

    /// Removes one `element`, returning `true` if there was one.
    public mutating func remove(element: T) -> Bool {
        self.remove(element, times: 1) == 1
    }

    /// Removes up to `times` copies of `element`, returning how many were
    /// removed.
    ///
    /// # Errors
    ///
    /// Panics when `times` is negative.
    public mutating func remove(element: T, times times: Int64) -> Int64 {
        if times < 0 { fatalError("Multiset.remove(_:times:): negative count"); }
        let current = self.occurrences(of: element);
        let removed = if times < current { times } else { current };
        if removed == 0 { return 0; }
        self.setCount(element, current - removed);
        removed
    }

    /// Removes every copy of `element`, returning how many there were.
    public mutating func removeAll(of element: T) -> Int64 {
        let current = self.occurrences(of: element);
        self.setCount(element, 0);
        current
    }

    /// Sets the count of `element` to exactly `count`, adding or removing
    /// copies. A count of `0` removes it.
    ///
    /// # Errors
    ///
    /// Panics when `count` is negative.
    public mutating func setCount(element: T, count: Int64) {
        if count < 0 { fatalError("Multiset.setCount: negative count"); }
        let current = self.occurrences(of: element);
        self.total = self.total - current + count;
        if count == 0 { let _ = self.counts.remove(element); return; }
        let _ = self.counts.insert(element, count);
    }

    /// Removes every element.
    public mutating func clear() {
        self.counts.clear();
        self.total = 0;
    }

    // ========================================================================
    // MULTISET ALGEBRA
    // ========================================================================

    /// Adds every element of `other`, summing counts.
    public mutating func formSum(other: Multiset[T, H]) {
        for (element, n) in other.counts {
            self.insert(element, times: n);
        }
    }

    /// Removes the elements of `other`, subtracting counts and stopping
    /// at zero.
    public mutating func formDifference(other: Multiset[T, H]) {
        for (element, n) in other.counts {
            self.remove(element, times: n);
        }
    }

    /// Returns the sum: each count is the two counts added.
    public func sum(other: Multiset[T, H]) -> Multiset[T, H] {
        var result = self.clone();
        result.formSum(other);
        result
    }

    /// Returns the difference: each count is `self`'s minus `other`'s,
    /// at least zero.
    public func difference(other: Multiset[T, H]) -> Multiset[T, H] {
        var result = self.clone();
        result.formDifference(other);
        result
    }

    /// Returns the union: each count is the larger of the two.
    public func union(other: Multiset[T, H]) -> Multiset[T, H] {
        var result = self.clone();
        for (element, n) in other.counts {
            if n > result.occurrences(of: element) { result.setCount(element, n); }
        }
        result
    }

    /// Returns the intersection: each count is the smaller of the two.
    public func intersection(other: Multiset[T, H]) -> Multiset[T, H] {
        var result = Multiset[T, H]();
        for (element, n) in self.counts {
            let theirs = other.occurrences(of: element);
            let smaller = if n < theirs { n } else { theirs };
            if smaller > 0 { result.insert(element, times: smaller); }
        }
        result
    }

    /// Returns `true` if no element appears more often in `self` than in
    /// `other`.
    public func isSubset(of other: Multiset[T, H]) -> Bool {
        if self.total > other.total { return false; }
        for (element, n) in self.counts {
            if n > other.occurrences(of: element) { return false; }
        }
        true
    }

    // ========================================================================
    // ITERATION
    // ========================================================================

    /// Iterates `(element, count)` pairs, each distinct element once, in
    /// hash order.
    public func iter() -> DictionaryIterator[T, Int64, GlobalAllocator] {
        self.counts.iter()
    }

    /// Every element, each repeated by its count, grouped by element.
    public func toArray() -> Array[T] {
        var result = Array[T](capacity: self.total);
        for (element, n) in self.counts {
            for _ in 0..<n {
                result.append(element);
            }
        }
        result
    }

    public func clone() -> Multiset[T, H] {
        Multiset(counts: self.counts.clone(), total: self.total)
    }
}

/// Two multisets are equal when every element has the same count.
extend Multiset[T, H]: Equatable {
    public func isEqual(to other: Multiset[T, H]) -> Bool {
        if self.total != other.total or self.counts.count != other.counts.count { return false; }
        for (element, n) in self.counts {
            if other.occurrences(of: element) != n { return false; }
        }
        true
    }
}

extend Multiset[T, H]: Formattable where T: Formattable {
    /// Writes `{a: 3, b: 1}` in hash order.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(char: '{');
        var first = true;
        for (element, n) in self.counts {
            if not first { writer.append(", "); }
            first = false;
            element.format(into: writer, options);
            writer.append(": \(n)");
        }
        writer.append(char: '}')
    }
}

/// `["a", "b", "a"]` literal syntax, selected by a `Multiset` annotation.
extend Multiset[T, H]: ExpressibleByArrayLiteral {
    type Element = T

    public init(consuming _arrayLiteralPointer _arrayLiteralPointer: lang.ptr[T], consuming _arrayLiteralCount _arrayLiteralCount: lang.i64) {
        // Release the literal's originals: the slice clones what it reads.
        let elements = LiteralSlice(pointer: _arrayLiteralPointer, count: _arrayLiteralCount);
        self.init(arrayLiteral: elements);
        unsafe elements.dropElements()
    }

    /// Creates a multiset from a literal, counting repeats.
    public init(arrayLiteral elements: LiteralSlice[T]) {
        self.init();
        var iter = elements.iter();
        while let .Some(element) = iter.next() {
            self.insert(element);
        }
    }
}
