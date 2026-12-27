// test: execution
// stdlib: true
// expect-exit: 0

// A hand-written init gives a reference field its reference. Today
// `self.r = r` writes through the field instead, which holds nothing yet, and
// the program crashes.
module Test

struct R { var id: Int64  mutating func bump() { self.id += 1; } }
struct Edit: not Static {
    var r: &mutating R
    init(r: &mutating R) { self.r = r; }
}

@main
func main() -> Int64 {
    var r = R(id: 1);
    var e = Edit(r);
    e.r.bump();
    if r.id != 2 { return 1 }
    0
}
