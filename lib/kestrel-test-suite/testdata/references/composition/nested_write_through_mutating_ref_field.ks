// test: execution
// stdlib: true
// expect-exit: 0

// `m.p.t.bump()`, where `p` is a `&mutating P` field, writes the referent. The
// address walk projected the field's slot, so it took the stored pointer's
// bytes for a `P`: the write was lost and later reads returned garbage.
module Test

struct R { var id: Int64  mutating func bump() { self.id += 1; } }
struct P { var t: R  var pair: (R, Int64) }
struct Edit: not Static { var p: &mutating P }

@main
func main() -> Int64 {
    var p = P(t: R(id: 1), pair: (R(id: 2), 3));
    let r = &mutating p;
    var m = Edit(p: r);
    m.p.t.bump();
    m.p.pair.0.bump();
    m.p.pair.1 += 7;
    if m.p.t.id != 2 { return 1 }
    if p.t.id != 2 { return 2 }
    if p.pair.0.id != 3 { return 3 }
    if p.pair.1 != 10 { return 4 }
    0
}
