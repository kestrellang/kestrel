// DisjointSet: union-find over the elements 0..<count.

module containers.disjoint_set

/// A partition of the elements `0..<count` into disjoint groups, with
/// near-constant-time merging and "same group?" queries. Also called
/// union-find.
///
/// Elements are `Int64` indices, so pair it with an `Array` or a
/// `SlotMap` that holds the real data. Every element starts in a group of
/// its own; `union` merges two groups and `find` names an element's group
/// by its representative element.
///
/// `find`, `union` and `isConnected` are O(α(n)) amortized, which is at
/// most 4 for any practical `n`. They are `mutating` because lookups
/// shorten the paths they walk (path halving).
///
/// # Examples
///
/// ```
/// var groups = DisjointSet(count: 5);
/// groups.union(0, 1);           // true
/// groups.union(3, 4);           // true
/// groups.union(1, 0);           // false: already together
/// groups.isConnected(0, 1);     // true
/// groups.isConnected(1, 3);     // false
/// groups.groupCount;            // 3
/// groups.groupSize(of: 4);      // 2
/// ```
///
/// # Representation
///
/// `parents(i)` is `i`'s parent in its group's tree; a root is its own
/// parent and represents the group. `sizes(root)` is the group's size
/// (only meaningful at roots). Union by size keeps the trees shallow.
public struct DisjointSet: Cloneable {
    var parents: Array[Int64]
    var sizes: Array[Int64]
    var groups: Int64

    /// @name Empty
    /// Creates a disjoint set with no elements.
    public init() {
        self.init(count: 0);
    }

    /// @name With Count
    /// Creates `count` elements, `0..<count`, each in its own group.
    ///
    /// # Errors
    ///
    /// Panics when `count` is negative.
    public init(count count: Int64) {
        if count < 0 { fatalError("DisjointSet(count:): negative count"); }
        self.parents = Array[Int64](capacity: count);
        self.sizes = Array[Int64](capacity: count);
        self.groups = 0;
        for _ in 0..<count {
            self.addElement();
        }
    }

    init(parents parents: Array[Int64], sizes sizes: Array[Int64], groups groups: Int64) {
        self.parents = parents;
        self.sizes = sizes;
        self.groups = groups;
    }

    /// The number of elements. O(1).
    public var count: Int64 { self.parents.count }

    /// `true` when there are no elements. O(1).
    public var isEmpty: Bool { self.parents.isEmpty }

    /// The number of separate groups. O(1).
    public var groupCount: Int64 { self.groups }

    /// Adds a new element in a group of its own and returns it.
    public mutating func addElement() -> Int64 {
        let element = self.parents.count;
        self.parents.append(element);
        self.sizes.append(1);
        self.groups = self.groups + 1;
        element
    }

    /// The representative of `element`'s group. Two elements are in the
    /// same group exactly when their representatives are equal.
    ///
    /// # Errors
    ///
    /// Panics when `element` is out of range.
    public mutating func find(element: Int64) -> Int64 {
        self.checkElement(element);
        var current = element;
        loop {
            let parent = self.parents(current);
            if parent == current { return current; }
            // Path halving: point at the grandparent and step there.
            let grandparent = self.parents(parent);
            self.parents(current) = grandparent;
            current = grandparent;
        }
    }

    /// Merges the groups of `a` and `b`. Returns `true` if they were
    /// separate.
    ///
    /// # Errors
    ///
    /// Panics when either element is out of range.
    public mutating func union(a: Int64, b: Int64) -> Bool {
        let rootA = self.find(a);
        let rootB = self.find(b);
        if rootA == rootB { return false; }
        let sizeA = self.sizes(rootA);
        let sizeB = self.sizes(rootB);
        // Hang the smaller tree under the larger one.
        if sizeA < sizeB {
            self.parents(rootA) = rootB;
            self.sizes(rootB) = sizeA + sizeB;
        } else {
            self.parents(rootB) = rootA;
            self.sizes(rootA) = sizeA + sizeB;
        }
        self.groups = self.groups - 1;
        true
    }

    /// Returns `true` if `a` and `b` are in the same group.
    public mutating func isConnected(a: Int64, b: Int64) -> Bool {
        self.find(a) == self.find(b)
    }

    /// The number of elements in `element`'s group.
    public mutating func groupSize(of element: Int64) -> Int64 {
        let root = self.find(element);
        self.sizes(root)
    }

    /// Every group as an ascending array of its elements. Groups are
    /// ordered by their smallest element.
    public mutating func allGroups() -> Array[Array[Int64]] {
        var result = Array[Array[Int64]](capacity: self.groups);
        // Slot in `result` for each root, or -1 until its group is seen.
        var slots = Array[Int64](capacity: self.parents.count);
        for _ in 0..<self.parents.count {
            slots.append(-1);
        }
        for element in 0..<self.parents.count {
            let root = self.find(element);
            if slots(root) < 0 {
                slots(root) = result.count;
                result.append(Array[Int64]());
            }
            result(slots(root)).append(element);
        }
        result
    }

    /// Puts every element back in a group of its own.
    public mutating func reset() {
        for element in 0..<self.parents.count {
            self.parents(element) = element;
            self.sizes(element) = 1;
        }
        self.groups = self.parents.count;
    }

    public func clone() -> DisjointSet {
        DisjointSet(parents: self.parents.clone(), sizes: self.sizes.clone(), groups: self.groups)
    }

    func checkElement(element: Int64) {
        if element < 0 or element >= self.parents.count {
            fatalError("DisjointSet: element \(element) out of range 0..<\(self.parents.count)");
        }
    }
}
