// test: execution
// stdlib: true
// expect-exit: 0

// What outlives the call may be stored through `mutating`: a `&T` parameter,
// a reference the argument already held, or one `self` had before.
module Test

struct Cursor: not Static {
    var xs: &Array[Int64]
    var i: Int64

    mutating func next() -> Int64? {
        if self.i >= self.xs.count { return null; }
        self.i += 1;
        self.xs(self.i - 1)
    }
    mutating func reset(to xs: &Array[Int64]) { self = Cursor(xs: xs, i: 0); }
    mutating func adopt(other: Cursor) { self = other; }
    mutating func take(consuming other: Cursor) { self = other; }
    mutating func copyFrom(other: Cursor) { self = Cursor(xs: other.xs, i: other.i); }
    mutating func rewind() { self = Cursor(xs: self.xs, i: 0); }
    func skipped(n: Int64) -> Cursor { Cursor(xs: self.xs, i: self.i + n) }
    mutating func skip(n: Int64) { self = self.skipped(n); }
    // Only reads `xs`, so it doesn't tie `self` to it.
    mutating func matches(xs: &Array[Int64]) -> Bool { self.i += 0; self.i == xs.count }
}
func swap(mutating a: Cursor, mutating b: Cursor) { let t = a; a = b; b = t; }

struct Log[W] where W: not Static {
    var out: W
    var n: Int64
    mutating func add(line: &String) { self.n += line.bytes.count; }
}

@main
func main() -> Int64 {
    let xs = [1, 2, 3];
    let ys = [7, 8];
    var c = Cursor(xs: xs, i: 0);
    c.reset(to: ys);
    if (c.next() ?? 0) != 7 { return 1; }
    if true {
        let one = 1;
        let d = Cursor(xs: xs, i: one);
        c.adopt(d);
        if (c.next() ?? 0) != 2 { return 2; }
        c.take(d);
        c.skip(one);
        if (c.next() ?? 0) != 3 { return 3; }
        c.copyFrom(d);
        let other = [9];
        if not c.matches(other) or c.matches([1, 2]) { return 4; }
    }
    c.rewind();
    var e = Cursor(xs: ys, i: 0);
    swap(c, e);
    if (c.next() ?? 0) != 7 or (e.next() ?? 0) != 1 { return 5; }

    var log = Log(out: c, n: 0);
    if true {
        let line = "ab";
        log.add(line);
        log.add("c" + "d");
    }
    if log.n != 4 { return 6; }
    0
}
