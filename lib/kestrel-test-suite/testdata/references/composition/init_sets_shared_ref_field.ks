// test: execution
// stdlib: true
// expect-exit: 0

// `self.r = r` in an init borrows the argument: no copy is made, on one path or
// on several.
module Test

struct R: not Copyable { var id: Int64 }
struct View: not Static {
    var r: &R
    init(r: &R) { self.r = r; }
    init(either a: &R, other b: &R, pickA: Bool) {
        if pickA { self.r = a; } else { self.r = b; }
    }
}

@main
func main() -> Int64 {
    let a = R(id: 1);
    let b = R(id: 2);
    if View(a).r.id != 1 { return 1 }
    if View(either: a, other: b, true).r.id != 1 { return 2 }
    if View(either: a, other: b, false).r.id != 2 { return 3 }
    0
}
