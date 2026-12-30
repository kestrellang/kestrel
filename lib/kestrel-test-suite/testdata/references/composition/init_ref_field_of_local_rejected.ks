// test: diagnostics
// stdlib: true

// What `self` keeps must outlive the init, whichever way the reference gets
// there.
module Test

struct R { var id: Int64 }
struct View: not Static {
    var r: &R
    init(local n: Int64) {
        let k = R(id: n);
        self.r = k; // ERROR(E494): cannot keep a reference to local `k` in `self`
    }
    init(temporary n: Int64) {
        self.r = R(id: n); // ERROR(E494): cannot keep a reference to a temporary in `self`
    }
    init(consuming consumed k: R) {
        self.r = k; // ERROR(E496): cannot keep a reference to consuming parameter `k` in `self`
    }
}
struct Inner: not Static { var r: &Int64 }
struct Outer: not Static {
    var v: Inner
    init() {
        let k = 5;
        self.v = Inner(r: k); // ERROR(E494): cannot keep a reference to local `k` in `self`
    }
}
