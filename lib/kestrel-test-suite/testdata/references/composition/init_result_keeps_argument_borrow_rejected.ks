// test: diagnostics
// stdlib: true

// A value built by a hand-written init carries the references it was given.
module Test

struct R { var id: Int64 }
struct View: not Static {
    var r: &R
    init(r: &R) { self.r = r; }
}
func dangling() -> View {
    let k = R(id: 1);
    View(k) // ERROR(E494): cannot return this value: it carries a reference that borrows local `k`
}
func fine(k: &R) -> View { View(k) }
