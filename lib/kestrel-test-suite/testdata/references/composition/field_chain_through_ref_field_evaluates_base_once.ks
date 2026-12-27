// test: execution
// stdlib: true
// expect-exit: 0

// Reading `hold(p).p.t.id`, where `p` is a `&P` field, calls `hold` once. The
// place walk used to lower the base, find a view it could not use, and leave
// the caller to lower the base again.
module Test

var calls: Int64 = 0;

struct R { var id: Int64  func show() -> Int64 { self.id } }
struct P { var t: R  var pair: (R, Int64) }
struct View: not Static { var p: &P }

func hold(p: &P) -> View { calls += 1; View(p: p) }

@main
func main() -> Int64 {
    let p = P(t: R(id: 1), pair: (R(id: 2), 3));
    if hold(p).p.t.id != 1 or calls != 1 { return 1 }
    if hold(p).p.pair.0.id != 2 or calls != 2 { return 2 }
    if hold(p).p.t.show() != 1 or calls != 3 { return 3 }
    0
}
