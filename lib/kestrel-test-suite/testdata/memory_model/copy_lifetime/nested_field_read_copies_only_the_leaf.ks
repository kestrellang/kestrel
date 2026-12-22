// test: execution
// stdlib: true
// expect-exit: 0

// Reading `p.q.r.id` walks the fields in place: only the part that is read is
// copied, never the fields on the way to it.
module Test

var clones: Int64 = 0;

struct R: Cloneable {
    var id: Int64
    func clone() -> R { clones += 1; R(id: self.id) }
}

struct Q { var r: R  var pair: (R, Int64) }
struct P { var q: Q }

func make() -> P { P(q: Q(r: R(id: 1), pair: (R(id: 2), 3))) }
func field(consuming p: P) -> Int64 { p.q.r.id }
func element(consuming p: P) -> Int64 { p.q.pair.0.id + p.q.pair.1 }
func leaf(consuming p: P) -> R { p.q.r }

@main
func main() -> Int64 {
    if field(make()) != 1 { return 1 }
    if element(make()) != 5 { return 2 }
    let local = make();
    if local.q.pair.0.id != 2 { return 3 }
    if make().q.pair.1 != 3 { return 4 }
    if clones != 0 { return 5 }
    if leaf(make()).id != 1 { return 6 }
    if clones != 1 { return 7 }
    0
}
