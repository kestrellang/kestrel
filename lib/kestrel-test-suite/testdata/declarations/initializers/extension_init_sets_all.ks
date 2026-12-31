// test: execution
// stdlib: true
// expect-exit: 0

// Defaults, delegation, whole-`self` assignment and failing early all leave
// nothing missing.
module Test

struct Pair {
    var a: Int64
    var b: Int64 = 4
    lazy var c: Int64 = 9
    static var made: Int64 = 0
}
extend Pair {
    init(q: Int64) { self.a = q; }
    init(delegates q: Int64) { self.init(q); self.b = self.a; }
    init(whole q: Int64) { self = Pair(q); }
    init(mayFail q: Int64)? { if q == 0 { return null; } self.a = q; }
    init(loops q: Int64) { loop { self.a = q; break; } }
    init(never q: Int64) { fatalError("no"); }
}
struct Empty { }
extend Empty { init(q: Int64) { } }

protocol Sized2 { init(size n: Int64) }
extend Sized2 { init(twice n: Int64) { self.init(size: n * 2); } }
struct Sz: Sized2 { var v: Int64 init(size n: Int64) { self.v = n; } }

@main
func main() -> Int64 {
    if Pair(1).b != 4 { return 1; }
    if Pair(delegates: 2).b != 2 { return 2; }
    if Pair(whole: 3).a != 3 { return 3; }
    if let some p = Pair(mayFail: 0) { return 4; }
    if Pair(loops: 5).a != 5 { return 5; }
    let e = Empty(1);
    if Sz(twice: 4).v != 8 { return 6; }
    0
}
