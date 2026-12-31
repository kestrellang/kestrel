// test: diagnostics
// stdlib: true

// A pattern that binds a reference out of a call result (`h.firstItem` is an
// `Optional[&Int64]`) keeps the owner borrowed until the binding's last read,
// so consuming a `not Copyable` owner before that is E498 (#348). Consuming it
// after the last read, or on a path that never reads the binding, is fine.
module Test

struct Holder: not Copyable {
    var items: [Int64];
    var firstItem: Optional[&Int64] { self.items.first }
}
func sink(consuming h: Holder) {}
func make() -> Holder { Holder(items: [7]) }

func ifLet() {
    let h = make();
    if let some v = h.firstItem {
        sink(h); // ERROR(E498): cannot consume `h` while a reference into it is live
        println(v);
    }
}

func guardLet() {
    let h = make();
    guard let some v = h.firstItem else { return; }
    sink(h); // ERROR(E498)
    println(v);
}

func arm() {
    let h = make();
    match h.firstItem {
        .Some(v) => {
            sink(h); // ERROR(E498)
            println(v);
        },
        .None => {}
    }
}

func onePath(c: Bool) {
    let h = make();
    if let some v = h.firstItem {
        if c {
            sink(h); // ERROR(E498)
        }
        println(v);
    }
}

func explicitDeinit() {
    let h = make();
    if let some v = h.firstItem {
        deinit h; // ERROR(E498)
        println(v);
    }
}

func parameter(consuming h: Holder) {
    if let some v = h.firstItem {
        sink(h); // ERROR(E498)
        println(v);
    }
}

func afterLastRead() {
    let h = make();
    if let some v = h.firstItem { println(v); sink(h); }
}

func copiedOut() {
    let h = make();
    if let some v = h.firstItem { let n = v; sink(h); println(n); }
}

func otherPath(c: Bool) {
    let h = make();
    if let some v = h.firstItem {
        if c { sink(h); } else { println(v); }
    }
}

func refilledEachTurn() {
    var h = make();
    for _ in 0..<2 {
        if let some v = h.firstItem { println(v); }
        sink(h);
        h = make();
    }
}
