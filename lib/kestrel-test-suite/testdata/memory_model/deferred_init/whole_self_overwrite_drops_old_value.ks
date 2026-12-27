// test: execution
// stdlib: true
// expect-exit: 0

// `self = v` and `self.init(...)` replace what the init has already built, in part
// or in whole, and drop it.
module Test

var dropped: Int64 = 0;
struct R: not Copyable {
    var id: Int64
    deinit { dropped += self.id; }
}
struct Pair: not Copyable {
    var a: R
    var b: R
    init(n: Int64) { self.a = R(id: n); self.b = R(id: n); }
    init(delegating n: Int64) { self.a = R(id: 1000); self.init(n); }
}
enum Choice: not Copyable {
    case Full(R)
    case Empty
    init(twice n: Int64) { self = .Full(R(id: n)); self = .Empty; }
    init(maybe n: Int64, first: Bool) {
        if first { self = .Full(R(id: n)); }
        self = .Full(R(id: 7));
    }
}
func delegateAfterField(n: Int64) {
    let p = Pair(delegating: 1);
}
func enumTwice(n: Int64) {
    let e = Choice(twice: 5);
}
func enumOneBranch(n: Int64) {
    let e = Choice(maybe: 5, n > 5);
}

@main
func main() -> Int64 {
    delegateAfterField(3);
    if dropped != 1002 { return 1 }
    dropped = 0;
    enumTwice(3);
    if dropped != 5 { return 2 }
    dropped = 0;
    enumOneBranch(3);
    if dropped != 7 { return 3 }
    dropped = 0;
    0
}
