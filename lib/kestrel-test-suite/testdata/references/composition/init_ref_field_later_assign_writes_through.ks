// test: execution
// stdlib: true
// expect-exit: 0

// The first assignment to a `&mutating` field points it somewhere; the next one
// writes through it.
module Test

struct R { var id: Int64  mutating func bump() { self.id += 1; } }
struct Edit: not Static {
    var r: &mutating R
    init(first r: &mutating R) { self.r = r; self.r = R(id: 9); }
}

@main
func main() -> Int64 {
    var a = R(id: 1);
    var e = Edit(first: a);
    if a.id != 9 { return 1 }
    e.r = R(id: 20);
    if a.id != 20 { return 2 }
    0
}
