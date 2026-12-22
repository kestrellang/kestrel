// test: execution
// stdlib: true
// expect-exit: 0

// A plain variable passed for a `&T` or `&mutating T` field or payload is
// borrowed, as it is for a parameter of that type. It used to be copied and
// the copy's bytes stored as the pointer: a segfault.
module Test

struct R { var id: Int64  mutating func bump() { self.id += 1; } }
struct View: not Static { var r: &R }
struct Edit: not Static { var r: &mutating R }
enum Either: not Static { case Read(&R) case Write(&mutating R) }

func edit(mutating r: R) -> Edit { Edit(r: r) }

@main
func main() -> Int64 {
    let fixed = R(id: 5);
    if View(r: fixed).r.id != 5 { return 1 }

    var r = R(id: 1);
    var e = Edit(r: r);
    e.r.bump();
    if r.id != 2 { return 2 }
    var f = edit(r);
    f.r.bump();
    if r.id != 3 { return 3 }

    match Either.Read(fixed) {
        .Read(v) => { if v.id != 5 { return 4 } },
        .Write(_) => { return 5 }
    };
    let w = Either.Write(r);
    match w {
        .Read(_) => { return 6 },
        .Write(v) => { v.id = 9; }
    };
    if r.id != 9 { return 7 }
    0
}
