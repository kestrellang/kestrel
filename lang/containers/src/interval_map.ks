// IntervalMap: values attached to ranges, queried by point or overlap.

module containers.interval_map

/// A collection of half-open intervals `start..<end`, each carrying a
/// value, that answers "which intervals contain this point?" and "which
/// overlap this range?".
///
/// Intervals may overlap and repeat. Queries take O(log n + k) for k
/// results. Inserting and removing are O(n), since the entries are kept
/// in one sorted array, so this suits data that is queried far more often
/// than it changes: syntax-highlight spans, calendar bookings, memory
/// regions, timelines.
///
/// Results and iteration come in order of start, then end; intervals
/// with the same bounds keep their insertion order.
///
/// # Examples
///
/// ```
/// var bookings = IntervalMap[Int64, String]();
/// bookings.insert(from: 9, to: 12, "standup");
/// bookings.insert(from: 11, to: 14, "lunch");
/// bookings.insert(from: 15, to: 16, "review");
/// bookings.values(containing: 11);           // ["standup", "lunch"]
/// bookings.values(containing: 12);           // ["lunch"]: ends are exclusive
/// bookings.entries(overlapping: 13, 16);     // lunch and review
/// bookings.contains(14);                     // false
/// ```
///
/// # Representation
///
/// `items` is sorted by `(start, end)` and read as an implicit balanced
/// search tree: the subtree over `lo..<hi` has its root at the midpoint.
/// `maxEnds(mid)` is the largest `end` in that subtree, which lets a query
/// skip subtrees that end before it starts. Every edit rebuilds
/// `maxEnds`.
public struct IntervalMap[K, V]: Iterable, Cloneable where K: Comparable {
    type Item = (K, K, V)
    type TargetIterator = ArrayIterator[(K, K, V)]

    var items: Array[(K, K, V)]
    var maxEnds: Array[K]

    /// @name Empty
    /// Creates an empty interval map.
    public init() {
        self.items = Array[(K, K, V)]();
        self.maxEnds = Array[K]();
    }

    init(items items: Array[(K, K, V)], maxEnds maxEnds: Array[K]) {
        self.items = items;
        self.maxEnds = maxEnds;
    }

    /// The number of intervals. O(1).
    public var count: Int64 { self.items.count }

    /// `true` when there are no intervals. O(1).
    public var isEmpty: Bool { self.items.isEmpty }

    /// The smallest start and the largest end, or `null` when empty.
    public var span: (K, K)? {
        if self.items.isEmpty { return .None; }
        let middle = self.items.count / 2;
        .Some((self.items(0).0, self.maxEnds(middle)))
    }

    // ========================================================================
    // QUERIES
    // ========================================================================

    /// The values of every interval with `start <= point < end`.
    public func values(containing point: K) -> Array[V] {
        var result = Array[V]();
        for entry in self.entries(containing: point) {
            result.append(entry.2);
        }
        result
    }

    /// Every `(start, end, value)` with `start <= point < end`.
    public func entries(containing point: K) -> Array[(K, K, V)] {
        var result = Array[(K, K, V)]();
        self.collect(0, self.items.count, point, point, true, result);
        result
    }

    /// Every `(start, end, value)` whose interval shares at least one
    /// point with `start..<end`. An empty query range overlaps nothing.
    public func entries(overlapping start: K, end: K) -> Array[(K, K, V)] {
        var result = Array[(K, K, V)]();
        if not (start < end) { return result; }
        self.collect(0, self.items.count, start, end, false, result);
        result
    }

    /// Returns `true` if some interval contains `point`.
    public func contains(point: K) -> Bool {
        not self.entries(containing: point).isEmpty
    }

    /// Appends the entries in the subtree over `lo..<hi` that match to
    /// `result`, in order. With `isPoint`, matches intervals containing
    /// `queryStart`; otherwise those overlapping `queryStart..<queryEnd`.
    func collect(lo: Int64, hi: Int64, queryStart: K, queryEnd: K, isPoint: Bool, mutating result: Array[(K, K, V)]) {
        if lo >= hi { return; }
        let mid = lo + (hi - lo) / 2;
        // Nothing here ends after the query starts.
        if self.maxEnds(mid) <= queryStart { return; }
        self.collect(lo, mid, queryStart, queryEnd, isPoint, result);
        let entry = self.items(mid);
        let startsInTime = if isPoint { entry.0 <= queryStart } else { entry.0 < queryEnd };
        // Entries from here on start too late, and so do the ones right of it.
        if not startsInTime { return; }
        if entry.1 > queryStart { result.append(entry); }
        self.collect(mid + 1, hi, queryStart, queryEnd, isPoint, result);
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Adds the interval `start..<end` with `value`. An empty interval
    /// (`start == end`) is stored but contains no points.
    ///
    /// # Errors
    ///
    /// Panics when `end < start`.
    public mutating func insert(from start: K, to end: K, value: V) {
        if end < start { fatalError("IntervalMap.insert: end is before start"); }
        // First position whose (start, end) sorts after the new one.
        var lo: Int64 = 0;
        var hi = self.items.count;
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            let entry = self.items(mid);
            if entry.0 < start or (entry.0 == start and entry.1 <= end) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        self.items.insert((start, end, value), at: lo);
        self.rebuild();
    }

    /// Removes every interval with exactly these bounds, returning their
    /// values in insertion order.
    public mutating func remove(from start: K, to end: K) -> Array[V] {
        var removed = Array[V]();
        var kept = Array[(K, K, V)](capacity: self.items.count);
        for entry in self.items {
            if entry.0 == start and entry.1 == end {
                removed.append(entry.2);
            } else {
                kept.append(entry);
            }
        }
        if removed.isEmpty { return removed; }
        self.items = kept;
        self.rebuild();
        removed
    }

    /// Keeps only the intervals for which `predicate` returns `true`.
    public mutating func retain(where predicate: (K, K, V) -> Bool) {
        var kept = Array[(K, K, V)](capacity: self.items.count);
        for entry in self.items {
            if predicate(entry.0, entry.1, entry.2) { kept.append(entry); }
        }
        self.items = kept;
        self.rebuild();
    }

    /// Removes every interval.
    public mutating func clear() {
        self.items = Array[(K, K, V)]();
        self.maxEnds = Array[K]();
    }

    /// Recomputes `maxEnds` for the whole tree. O(n).
    mutating func rebuild() {
        var ends = Array[K](capacity: self.items.count);
        for entry in self.items {
            ends.append(entry.1);
        }
        self.maxEnds = ends;
        let _ = self.fillMaxEnds(0, self.items.count);
    }

    /// Sets `maxEnds` for the subtree over `lo..<hi`, which is non-empty,
    /// and returns its largest end. Leaves an empty subtree alone.
    mutating func fillMaxEnds(lo: Int64, hi: Int64) -> K? {
        if lo >= hi { return .None; }
        let mid = lo + (hi - lo) / 2;
        var largest = self.items(mid).1;
        if let .Some(left) = self.fillMaxEnds(lo, mid) {
            if left > largest { largest = left; }
        }
        if let .Some(right) = self.fillMaxEnds(mid + 1, hi) {
            if right > largest { largest = right; }
        }
        self.maxEnds(mid) = largest;
        .Some(largest)
    }

    // ========================================================================
    // ITERATION
    // ========================================================================

    /// Iterates `(start, end, value)` in order of start, then end.
    public func iter() -> ArrayIterator[(K, K, V)] {
        self.items.iter()
    }

    public func clone() -> IntervalMap[K, V] {
        IntervalMap(items: self.items.clone(), maxEnds: self.maxEnds.clone())
    }
}

/// Two interval maps are equal when they hold the same intervals with
/// equal values in the same order.
extend IntervalMap[K, V]: Equatable where V: Equatable {
    public func isEqual(to other: IntervalMap[K, V]) -> Bool {
        if self.items.count != other.items.count { return false; }
        for i in 0..<self.items.count {
            let mine = self.items(i);
            let theirs = other.items(i);
            if not (mine.0 == theirs.0 and mine.1 == theirs.1 and mine.2 == theirs.2) { return false; }
        }
        true
    }
}

extend IntervalMap[K, V]: Formattable where K: Formattable, V: Formattable {
    /// Writes `{[9, 12): standup, [11, 14): lunch}` in order.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(char: '{');
        for (i, entry) in self.items.iter().enumerate() {
            if i > 0 { writer.append(", "); }
            writer.append(char: '[');
            entry.0.format(into: writer, options);
            writer.append(", ");
            entry.1.format(into: writer, options);
            writer.append("): ");
            entry.2.format(into: writer, options);
        }
        writer.append(char: '}')
    }
}
