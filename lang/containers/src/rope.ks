// Rope: text stored as a balanced tree of chunks, for cheap edits anywhere.

module containers.rope

/// Largest leaf, in bytes. Joining two leaves that fit together in one
/// merges them, so edits don't leave the tree full of tiny chunks.
func maxLeafBytes() -> Int64 { 1024 }

/// One node: a leaf holding a chunk of text, or a branch over two
/// subtrees. Both cache their subtree's byte length, newline count and
/// height.
struct RopeNode {
    /// The chunk, for a leaf; empty for a branch.
    var text: String
    /// Left and right subtrees of a branch; `-1` for a leaf.
    var left: Int64
    var right: Int64
    var length: Int64
    var newlines: Int64
    var height: Int64
}

/// Text that supports cheap inserts and removals anywhere, for editors
/// and other large, often-edited buffers.
///
/// A `String` edit in the middle copies everything after it, so it is
/// O(n). A rope keeps the text as a balanced tree of chunks of up to 1 KiB
/// and splits and joins subtrees instead: insert, remove, slicing, line
/// lookup and byte lookup are all O(log n) plus the size of the text
/// moved.
///
/// Offsets are UTF-8 byte offsets, like the rest of the std's string
/// APIs. An offset that falls inside a character is an error. Lines are
/// separated by `\n`; a rope with no newlines has one line.
///
/// # Examples
///
/// ```
/// var doc = Rope("hello world");
/// doc.insert("brave new ", at: 6);   // "hello brave new world"
/// doc.remove(range: 0..<6);           // "brave new world"
/// doc.append("\nbye");
/// doc.lineCount;                      // 2
/// doc.byteOffset(ofLine: 1);          // 16
/// doc.slice(range: 6..<9);            // "new"
/// "\(doc)";                           // "brave new world\nbye"
/// ```
///
/// # Representation
///
/// An AVL-balanced binary tree stored in `nodes` by index, rooted at
/// `root` (`-1` when empty). Leaves hold the text in order. Nodes that
/// edits free go on `freeNodes` for reuse.
public struct Rope: Cloneable, Equatable, Formattable {
    var nodes: Array[RopeNode]
    var freeNodes: Array[Int64]
    var root: Int64

    /// @name Empty
    /// Creates an empty rope.
    public init() {
        self.nodes = Array[RopeNode]();
        self.freeNodes = Array[Int64]();
        self.root = -1;
    }

    /// @name From Text
    /// Creates a rope holding `text`.
    public init(text: String) {
        self.nodes = Array[RopeNode]();
        self.freeNodes = Array[Int64]();
        self.root = -1;
        self.root = self.build(text);
    }

    init(nodes nodes: Array[RopeNode], freeNodes freeNodes: Array[Int64], root root: Int64) {
        self.nodes = nodes;
        self.freeNodes = freeNodes;
        self.root = root;
    }

    // ========================================================================
    // PROPERTIES
    // ========================================================================

    /// The length in UTF-8 bytes. O(1).
    public var byteCount: Int64 { self.lengthOf(self.root) }

    /// `true` when the rope holds no text. O(1).
    public var isEmpty: Bool { self.root < 0 }

    /// The number of lines: one more than the number of `\n`s. O(1).
    public var lineCount: Int64 { self.newlinesOf(self.root) + 1 }

    // ========================================================================
    // READING
    // ========================================================================

    /// The byte at `offset`.
    ///
    /// # Errors
    ///
    /// Panics when `offset` is out of range.
    public func byte(at offset: Int64) -> UInt8 {
        if offset < 0 or offset >= self.byteCount { fatalError("Rope.byte(at:): offset out of range"); }
        var node = self.root;
        var local = offset;
        loop {
            let current = self.nodes(node);
            if current.left < 0 { return current.text.bytes(local); }
            let leftLength = self.lengthOf(current.left);
            if local < leftLength {
                node = current.left;
            } else {
                local = local - leftLength;
                node = current.right;
            }
        }
    }

    /// The text in `range` of byte offsets.
    ///
    /// # Errors
    ///
    /// Panics when the range is out of bounds or splits a character.
    public func slice(range range: Range[Int64]) -> String {
        self.checkRange(range);
        var result = String();
        self.appendText(of: self.root, from: range.start, to: range.end, into: result);
        result
    }

    /// The whole text as one `String`.
    public func toString() -> String {
        var result = String(capacity: self.byteCount);
        self.appendText(of: self.root, from: 0, to: self.byteCount, into: result);
        result
    }

    /// The leaf chunks in order. Joined, they are the whole text.
    public func chunks() -> Array[String] {
        var result = Array[String]();
        self.appendChunks(of: self.root, into: result);
        result
    }

    /// The byte offset where line `line` (counting from 0) starts.
    ///
    /// # Errors
    ///
    /// Panics when `line` is not in `0..<lineCount`.
    public func byteOffset(ofLine line: Int64) -> Int64 {
        if line < 0 or line >= self.lineCount { fatalError("Rope.byteOffset(ofLine:): line out of range"); }
        if line == 0 { return 0; }
        // Find the `line`-th newline; the line starts just after it.
        var node = self.root;
        var remaining = line;
        var base: Int64 = 0;
        loop {
            let current = self.nodes(node);
            if current.left < 0 {
                for (i, b) in current.text.bytes.iter().enumerate() {
                    if b == 10 {
                        remaining = remaining - 1;
                        if remaining == 0 { return base + i + 1; }
                    }
                }
                fatalError("Rope: newline counts out of sync");
            }
            let leftNewlines = self.newlinesOf(current.left);
            if remaining <= leftNewlines {
                node = current.left;
            } else {
                remaining = remaining - leftNewlines;
                base = base + self.lengthOf(current.left);
                node = current.right;
            }
        }
    }

    /// The line (counting from 0) that byte `offset` is on. An offset
    /// equal to `byteCount` is on the last line.
    ///
    /// # Errors
    ///
    /// Panics when `offset` is not in `0...byteCount`.
    public func line(at offset: Int64) -> Int64 {
        if offset < 0 or offset > self.byteCount { fatalError("Rope.line(at:): offset out of range"); }
        var node = self.root;
        var local = offset;
        var line: Int64 = 0;
        while node >= 0 {
            let current = self.nodes(node);
            if current.left < 0 {
                for i in 0..<local {
                    if current.text.bytes(i) == 10 { line = line + 1; }
                }
                return line
            }
            let leftLength = self.lengthOf(current.left);
            if local < leftLength {
                node = current.left;
            } else {
                line = line + self.newlinesOf(current.left);
                local = local - leftLength;
                node = current.right;
            }
        }
        line
    }

    /// The text of line `line` (counting from 0), without its `\n`.
    ///
    /// # Errors
    ///
    /// Panics when `line` is not in `0..<lineCount`.
    public func lineText(line: Int64) -> String {
        let start = self.byteOffset(ofLine: line);
        let end = if line + 1 < self.lineCount { self.byteOffset(ofLine: line + 1) - 1 } else { self.byteCount };
        self.slice(range: start..<end)
    }

    // ========================================================================
    // EDITING
    // ========================================================================

    /// Inserts `text` at byte `offset`.
    ///
    /// # Errors
    ///
    /// Panics when `offset` is out of range or inside a character.
    public mutating func insert(text: String, at offset: Int64) {
        self.checkBoundary(offset);
        if text.isEmpty { return; }
        let parts = self.split(self.root, offset);
        let middle = self.build(text);
        self.root = self.join(self.join(parts.0, middle), parts.1);
    }

    /// Appends `text` at the end.
    public mutating func append(text: String) {
        if text.isEmpty { return; }
        let tail = self.build(text);
        self.root = self.join(self.root, tail);
    }

    /// Appends every chunk of `other`, leaving `other` unchanged.
    public mutating func append(rope other: Rope) {
        for chunk in other.chunks() {
            self.append(chunk);
        }
    }

    /// Removes the bytes in `range`.
    ///
    /// # Errors
    ///
    /// Panics when the range is out of bounds or splits a character.
    public mutating func remove(range range: Range[Int64]) {
        self.checkRange(range);
        if range.isEmpty { return; }
        let head = self.split(self.root, range.start);
        let tail = self.split(head.1, range.end - range.start);
        self.freeTree(tail.0);
        self.root = self.join(head.0, tail.1);
    }

    /// Replaces the bytes in `range` with `text`.
    ///
    /// # Errors
    ///
    /// Panics when the range is out of bounds or splits a character.
    public mutating func replace(range range: Range[Int64], with text: String) {
        self.remove(range: range);
        self.insert(text, at: range.start);
    }

    /// Splits off and returns the text from byte `offset` on, leaving the
    /// text before it.
    ///
    /// # Errors
    ///
    /// Panics when `offset` is out of range or inside a character.
    public mutating func split(off offset: Int64) -> Rope {
        self.checkBoundary(offset);
        let tail = Rope(self.slice(range: offset..<self.byteCount));
        self.remove(range: offset..<self.byteCount);
        tail
    }

    /// Removes all text.
    public mutating func clear() {
        self.nodes = Array[RopeNode]();
        self.freeNodes = Array[Int64]();
        self.root = -1;
    }

    // ========================================================================
    // CONFORMANCES
    // ========================================================================

    public func clone() -> Rope {
        Rope(nodes: self.nodes.clone(), freeNodes: self.freeNodes.clone(), root: self.root)
    }

    /// Two ropes are equal when they hold the same text, however it is
    /// chunked.
    public func isEqual(to other: Rope) -> Bool {
        if self.byteCount != other.byteCount { return false; }
        self.toString() == other.toString()
    }

    /// Writes the text.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        for chunk in self.chunks() {
            writer.append(chunk);
        }
    }

    // ========================================================================
    // TREE (Internal)
    // ========================================================================

    func lengthOf(node: Int64) -> Int64 { if node < 0 { 0 } else { self.nodes(node).length } }

    func newlinesOf(node: Int64) -> Int64 { if node < 0 { 0 } else { self.nodes(node).newlines } }

    func heightOf(node: Int64) -> Int64 { if node < 0 { 0 } else { self.nodes(node).height } }

    func isLeaf(node: Int64) -> Bool { node >= 0 and self.nodes(node).left < 0 }

    /// Stores `node` in a free slot or a new one and returns its index.
    mutating func allocate(node: RopeNode) -> Int64 {
        if let .Some(slot) = self.freeNodes.popLast() {
            self.nodes(slot) = node;
            return slot
        }
        self.nodes.append(node);
        self.nodes.count - 1
    }

    /// Frees one node, dropping its text.
    mutating func release(node: Int64) {
        self.nodes(node) = RopeNode(text: String(), left: -1, right: -1, length: 0, newlines: 0, height: 0);
        self.freeNodes.append(node);
    }

    /// Frees `node` and everything under it.
    mutating func freeTree(node: Int64) {
        if node < 0 { return; }
        let current = self.nodes(node);
        self.freeTree(current.left);
        self.freeTree(current.right);
        self.release(node);
    }

    /// A new leaf for `text`, which fits in one leaf; `-1` when empty.
    mutating func leaf(text: String) -> Int64 {
        if text.isEmpty { return -1; }
        var newlines: Int64 = 0;
        for b in text.bytes {
            if b == 10 { newlines = newlines + 1; }
        }
        self.allocate(RopeNode(text: text, left: -1, right: -1, length: text.bytes.count, newlines: newlines, height: 1))
    }

    /// A balanced tree of leaves for `text` of any length, cut on
    /// character boundaries.
    mutating func build(text: String) -> Int64 {
        let total = text.bytes.count;
        var leaves = Array[Int64]();
        var start: Int64 = 0;
        while start < total {
            var end = if start + maxLeafBytes() < total { start + maxLeafBytes() } else { total };
            // Back off continuation bytes so the cut lands between characters.
            while end < total and (text.bytes(end) & 0xC0) == 0x80 {
                end = end - 1
            }
            leaves.append(self.leaf(text.asSlice().subslice(from: start, to: end).toOwned()));
            start = end;
        }
        self.balanced(leaves, 0, leaves.count)
    }

    /// A balanced tree over `leaves(from..<to)`.
    mutating func balanced(leaves: Array[Int64], from: Int64, to: Int64) -> Int64 {
        if from >= to { return -1; }
        if to - from == 1 { return leaves(from); }
        let middle = from + (to - from) / 2;
        let left = self.balanced(leaves, from, middle);
        let right = self.balanced(leaves, middle, to);
        self.branch(left, right)
    }

    /// A new branch over two non-empty subtrees.
    mutating func branch(left: Int64, right: Int64) -> Int64 {
        let n = self.allocate(RopeNode(text: String(), left: left, right: right, length: 0, newlines: 0, height: 0));
        self.update(n);
        n
    }

    /// Recomputes branch `n`'s cached totals from its children.
    mutating func update(n: Int64) {
        let left = self.nodes(n).left;
        let right = self.nodes(n).right;
        self.nodes(n).length = self.lengthOf(left) + self.lengthOf(right);
        self.nodes(n).newlines = self.newlinesOf(left) + self.newlinesOf(right);
        let leftHeight = self.heightOf(left);
        let rightHeight = self.heightOf(right);
        self.nodes(n).height = 1 + (if leftHeight > rightHeight { leftHeight } else { rightHeight });
    }

    /// Concatenates two trees, keeping the result balanced.
    mutating func join(a: Int64, b: Int64) -> Int64 {
        if a < 0 { return b; }
        if b < 0 { return a; }
        if self.isLeaf(a) and self.isLeaf(b) and self.lengthOf(a) + self.lengthOf(b) <= maxLeafBytes() {
            var text = self.nodes(a).text;
            text.append(self.nodes(b).text.asSlice());
            self.release(a);
            self.release(b);
            return self.leaf(text)
        }
        let heightA = self.heightOf(a);
        let heightB = self.heightOf(b);
        if heightA > heightB + 1 {
            // `a` is taller, so it is a branch: join `b` onto its right spine.
            let joined = self.join(self.nodes(a).right, b);
            self.nodes(a).right = joined;
            self.update(a);
            return self.rebalance(a)
        }
        if heightB > heightA + 1 {
            let joined = self.join(a, self.nodes(b).left);
            self.nodes(b).left = joined;
            self.update(b);
            return self.rebalance(b)
        }
        self.branch(a, b)
    }

    /// Splits `node` at byte `offset` into the trees before and after it.
    /// Consumes `node`.
    mutating func split(node: Int64, offset: Int64) -> (Int64, Int64) {
        if node < 0 { return (-1, -1); }
        if offset <= 0 { return (-1, node); }
        if offset >= self.lengthOf(node) { return (node, -1); }
        let current = self.nodes(node);
        if current.left < 0 {
            let before = current.text.asSlice().subslice(from: 0, to: offset).toOwned();
            let after = current.text.asSlice().subslice(from: offset, to: current.length).toOwned();
            self.release(node);
            let left = self.leaf(before);
            return (left, self.leaf(after))
        }
        self.release(node);
        let leftLength = self.lengthOf(current.left);
        if offset <= leftLength {
            let parts = self.split(current.left, offset);
            return (parts.0, self.join(parts.1, current.right))
        }
        let parts = self.split(current.right, offset - leftLength);
        (self.join(current.left, parts.0), parts.1)
    }

    /// Restores the AVL balance at branch `n` and returns the subtree's
    /// new root.
    mutating func rebalance(n: Int64) -> Int64 {
        let left = self.nodes(n).left;
        let right = self.nodes(n).right;
        let balance = self.heightOf(left) - self.heightOf(right);
        if balance > 1 {
            if self.heightOf(self.nodes(left).left) < self.heightOf(self.nodes(left).right) {
                self.nodes(n).left = self.rotateLeft(left);
            }
            return self.rotateRight(n)
        }
        if balance < -1 {
            if self.heightOf(self.nodes(right).right) < self.heightOf(self.nodes(right).left) {
                self.nodes(n).right = self.rotateRight(right);
            }
            return self.rotateLeft(n)
        }
        n
    }

    /// Lifts `n`'s left child above it.
    mutating func rotateRight(n: Int64) -> Int64 {
        let pivot = self.nodes(n).left;
        self.nodes(n).left = self.nodes(pivot).right;
        self.update(n);
        self.nodes(pivot).right = n;
        self.update(pivot);
        pivot
    }

    /// Lifts `n`'s right child above it.
    mutating func rotateLeft(n: Int64) -> Int64 {
        let pivot = self.nodes(n).right;
        self.nodes(n).right = self.nodes(pivot).left;
        self.update(n);
        self.nodes(pivot).left = n;
        self.update(pivot);
        pivot
    }

    /// Appends the bytes `from..<to` of `node`'s subtree to `result`.
    func appendText(of node: Int64, from start: Int64, to end: Int64, mutating into result: String) {
        if node < 0 or start >= end { return; }
        let current = self.nodes(node);
        if current.left < 0 {
            result.append(current.text.asSlice().subslice(from: start, to: end));
            return;
        }
        let leftLength = self.lengthOf(current.left);
        if start < leftLength {
            let leftEnd = if end < leftLength { end } else { leftLength };
            self.appendText(of: current.left, from: start, to: leftEnd, into: result);
        }
        if end > leftLength {
            let rightStart = if start > leftLength { start - leftLength } else { 0 };
            self.appendText(of: current.right, from: rightStart, to: end - leftLength, into: result);
        }
    }

    func appendChunks(of node: Int64, mutating into result: Array[String]) {
        if node < 0 { return; }
        let current = self.nodes(node);
        if current.left < 0 {
            result.append(current.text);
            return;
        }
        self.appendChunks(of: current.left, into: result);
        self.appendChunks(of: current.right, into: result);
    }

    /// Panics unless `offset` is in `0...byteCount` and between characters.
    func checkBoundary(offset: Int64) {
        if offset < 0 or offset > self.byteCount { fatalError("Rope: offset \(offset) out of range 0...\(self.byteCount)"); }
        if offset < self.byteCount and (self.byte(at: offset) & 0xC0) == 0x80 {
            fatalError("Rope: offset \(offset) is inside a character");
        }
    }

    /// Panics unless `range` is within the text and both ends are between
    /// characters.
    func checkRange(range: Range[Int64]) {
        if range.end < range.start { fatalError("Rope: range ends before it starts"); }
        self.checkBoundary(range.start);
        self.checkBoundary(range.end);
    }
}
