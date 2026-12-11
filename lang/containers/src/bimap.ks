// BiMap: a one-to-one map that looks up in both directions.

module containers.bimap

/// A one-to-one map between left values and right values, with O(1)
/// lookup in both directions.
///
/// Each left value pairs with at most one right value and the other way
/// round. `insert` keeps that true by removing whatever pairs the new
/// pair collides with and returning them; `tryInsert` refuses instead.
///
/// Iteration yields `(left, right)` pairs in hash order of the left side.
///
/// # Examples
///
/// ```
/// var codes = BiMap[String, Int64]();
/// codes.insert("ok", 200);
/// codes.insert("not found", 404);
/// codes.right(for: "ok");        // Some(200)
/// codes.left(for: 404);          // Some("not found")
/// codes.insert("found", 404);    // [("not found", 404)]: 404 moved
/// codes.tryInsert("ok", 201);    // false: "ok" is taken
/// ```
///
/// # Representation
///
/// `forward` maps left to right and `backward` right to left. Every
/// method keeps them exact mirrors of each other.
public struct BiMap[L, R]: Iterable, Cloneable where L: Hashable, R: Hashable {
    type Item = (L, R)
    type TargetIterator = DictionaryIterator[L, R, GlobalAllocator]

    var forward: Dictionary[L, R]
    var backward: Dictionary[R, L]

    /// @name Empty
    /// Creates an empty bimap with no allocation.
    public init() {
        self.forward = Dictionary[L, R]();
        self.backward = Dictionary[R, L]();
    }

    /// @name From Pairs
    /// Creates a bimap from `(left, right)` pairs. A later pair replaces
    /// any earlier pairs it collides with, as `insert` does.
    public init[I](from pairs: I) where I: Iterable, I: not Static, I.Item = (L, R) {
        self.init();
        var iter = pairs.iter();
        while let .Some(pair) = iter.next() {
            let _ = self.insert(pair.0, pair.1);
        }
    }

    init(forward forward: Dictionary[L, R], backward backward: Dictionary[R, L]) {
        self.forward = forward;
        self.backward = backward;
    }

    /// The number of pairs. O(1).
    public var count: Int64 { self.forward.count }

    /// `true` when the bimap has no pairs. O(1).
    public var isEmpty: Bool { self.forward.isEmpty }

    // ========================================================================
    // LOOKUP
    // ========================================================================

    /// The right value paired with `left`, or `null`.
    public func right(for left: L) -> R? {
        guard let .Some(right) = self.forward(left) else { return .None; }
        .Some(right)
    }

    /// The left value paired with `right`, or `null`.
    public func left(for right: R) -> L? {
        guard let .Some(left) = self.backward(right) else { return .None; }
        .Some(left)
    }

    /// Returns `true` if `left` is paired.
    public func containsLeft(left: L) -> Bool {
        self.forward.contains(left)
    }

    /// Returns `true` if `right` is paired.
    public func containsRight(right: R) -> Bool {
        self.backward.contains(right)
    }

    /// Every left value, in hash order.
    public var lefts: Array[L] {
        var result = Array[L](capacity: self.count);
        for (left, _) in self.forward {
            result.append(left);
        }
        result
    }

    /// Every right value, in hash order.
    public var rights: Array[R] {
        var result = Array[R](capacity: self.count);
        for (right, _) in self.backward {
            result.append(right);
        }
        result
    }

    // ========================================================================
    // MUTATION
    // ========================================================================

    /// Pairs `left` with `right`, first removing any pair that uses
    /// either. Returns the removed pairs: none, one, or two (one per side).
    /// Inserting a pair that is already present removes nothing.
    public mutating func insert(left: L, right: R) -> Array[(L, R)] {
        var removed = Array[(L, R)]();
        if let .Some(oldRight) = self.removeLeft(left) {
            removed.append((left, oldRight));
        }
        if let .Some(oldLeft) = self.removeRight(right) {
            removed.append((oldLeft, right));
        }
        let _ = self.forward.insert(left, right);
        let _ = self.backward.insert(right, left);
        if removed.count == 1 and removed(0).0 == left and removed(0).1 == right {
            return Array[(L, R)]()
        }
        removed
    }

    /// Pairs `left` with `right` only if neither is paired yet. Returns
    /// `true` if it inserted.
    public mutating func tryInsert(left: L, right: R) -> Bool {
        if self.forward.contains(left) or self.backward.contains(right) { return false; }
        let _ = self.forward.insert(left, right);
        let _ = self.backward.insert(right, left);
        true
    }

    /// Removes the pair for `left`, returning its right value.
    public mutating func removeLeft(left: L) -> R? {
        guard let .Some(right) = self.forward.remove(left) else { return .None; }
        let _ = self.backward.remove(right);
        .Some(right)
    }

    /// Removes the pair for `right`, returning its left value.
    public mutating func removeRight(right: R) -> L? {
        guard let .Some(left) = self.backward.remove(right) else { return .None; }
        let _ = self.forward.remove(left);
        .Some(left)
    }

    /// Keeps only the pairs for which `predicate` returns `true`.
    public mutating func retain(where predicate: (L, R) -> Bool) {
        self.forward.retain(where: predicate);
        self.backward.retain(where: { (right, left) in predicate(left, right) });
    }

    /// Removes every pair.
    public mutating func clear() {
        self.forward.clear();
        self.backward.clear();
    }

    // ========================================================================
    // ITERATION
    // ========================================================================

    /// Iterates `(left, right)` pairs in hash order of the left side.
    public func iter() -> DictionaryIterator[L, R, GlobalAllocator] {
        self.forward.iter()
    }

    /// The same pairs with the sides swapped.
    public func inverted() -> BiMap[R, L] {
        BiMap[R, L](forward: self.backward.clone(), backward: self.forward.clone())
    }

    public func clone() -> BiMap[L, R] {
        BiMap(forward: self.forward.clone(), backward: self.backward.clone())
    }
}

/// Two bimaps are equal when they hold the same pairs.
extend BiMap[L, R]: Equatable {
    public func isEqual(to other: BiMap[L, R]) -> Bool {
        if self.count != other.count { return false; }
        for (left, right) in self.forward {
            guard let .Some(theirs) = other.right(for: left) else { return false; }
            if not (theirs == right) { return false; }
        }
        true
    }
}

extend BiMap[L, R]: Formattable where L: Formattable, R: Formattable {
    /// Writes `{a <-> 1, b <-> 2}` in hash order of the left side.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.append(char: '{');
        var first = true;
        for (left, right) in self.forward {
            if not first { writer.append(", "); }
            first = false;
            left.format(into: writer, options);
            writer.append(" <-> ");
            right.format(into: writer, options);
        }
        writer.append(char: '}')
    }
}
