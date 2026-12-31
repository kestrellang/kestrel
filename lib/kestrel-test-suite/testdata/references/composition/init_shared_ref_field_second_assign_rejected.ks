// test: diagnostics
// stdlib: true

// Once a `&T` field is set, assigning it is a write through a shared reference.
module Test

struct R { var id: Int64 }
struct View: not Static {
    var r: &R
    init(r: &R) {
        self.r = r;
        self.r = R(id: 9); // ERROR(E208): cannot assign through a shared reference
    }
}
