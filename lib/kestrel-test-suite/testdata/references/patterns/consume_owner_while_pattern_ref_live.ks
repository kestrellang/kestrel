// test: execution
// stdlib: true
// expect-exit: 0

// Consuming a Copyable collection while a pattern-bound reference into it is
// still read must copy the collection, not move it: `v` is a hidden `&String`
// into its buffer, and moving would free that buffer under it (#348). The
// same holds for a `.Some(v)` arm, a `guard let`, a dictionary lookup, a
// `refs()` loop element, and a reference borrowed from either of two owners.
module Test

func sink(consuming xs: [String]) {}
func sinkMap(consuming d: [String: String]) {}

// Long enough to live on the heap, and built at run time.
func text() -> String {
    var s = "a string that ";
    s.append("does not fit inline");
    s
}

func ifLet() -> Bool {
    let xs = [text()];
    if let some v = xs.first { sink(xs); return v == text(); }
    false
}

func guardLet() -> Bool {
    let xs = [text()];
    guard let some v = xs.first else { return false; }
    sink(xs);
    v == text()
}

func arm() -> Bool {
    let xs = [text()];
    match xs.first {
        .Some(v) => { sink(xs); v == text() },
        .None => false
    }
}

func lookup() -> Bool {
    var d: [String: String] = [:];
    let _ = d.insert("k", text());
    if let some v = d("k") { sinkMap(d); return v == text(); }
    false
}

func loopElement() -> Bool {
    let xs = [text()];
    for r in xs.refs() { sink(xs); return r == text(); }
    false
}

func pick(a: [String], b: [String]) -> Optional[&String] { b.first }

func eitherOwner() -> Bool {
    let xs = [text()];
    let ys = [text()];
    if let some v = pick(xs, ys) { sink(xs); sink(ys); return v == text(); }
    false
}

@main
func main() -> Int64 {
    if not ifLet() { return 1; }
    if not guardLet() { return 2; }
    if not arm() { return 3; }
    if not lookup() { return 4; }
    if not loopElement() { return 5; }
    if not eitherOwner() { return 6; }
    0
}
