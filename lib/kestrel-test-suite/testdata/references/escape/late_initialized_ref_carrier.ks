// test: diagnostics
// stdlib: true

// A variable set on some branches carries the reference each branch gave it,
// and copying it copies that, not a reference to the variable.
module Test

struct View: not Static { var r: &Int64 }

func fine(b: View, c: Bool) -> View {
    var t: View;
    if c { t = b; } else { t = View(r: b.r); }
    let u = t;
    u
}
func oneBranch(b: View, c: Bool) -> View {
    let k = 3;
    var t: View;
    if c { t = b; } else { t = View(r: k); }
    let u = t;
    u // ERROR(E494): it carries a reference that borrows a temporary
}
func loops(b: View) -> View {
    let k = 3;
    var t = b;
    for i in 0..<3 { t = View(r: k); }
    let u = t;
    u // ERROR(E494): it carries a reference that borrows a temporary
}
