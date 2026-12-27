// test: diagnostics
// stdlib: true

// A reference field is a stored field like any other: it must be set, and set
// before it is read.
module Test

struct R { var id: Int64 }
struct View: not Static {
    var r: &R
    init(never r: &R) { } // ERROR(E005)
    init(late r: &R) {
        let early = self.r.id; // ERROR(E007): cannot read field 'r' before it is initialized
        self.r = r;
    }
}
