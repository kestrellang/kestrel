// test: diagnostics
// stdlib: true

// A reference to a field of a local borrows the local, even when another
// field of that local holds a reference that outlives the call.
module Test

struct View: not Static { var r: &Int64 }
struct Pair: not Static { var v: View  var n: Int64 }

func direct(o: View) -> View {
    var w = Pair(v: o, n: 9);
    View(r: w.n) // ERROR(E494): carries a reference that borrows
}
func bound(o: View) -> View {
    var w = Pair(v: o, n: 9);
    let z = View(r: w.n);
    z // ERROR(E494): carries a reference that borrows
}
func stored(o: View) -> View {
    var k = 3;
    var w = Pair(v: o, n: 1);
    w.v = View(r: k);
    w.v // ERROR(E494): carries a reference that borrows
}
func heldRefIsFine(o: View) -> View {
    var w = Pair(v: o, n: 9);
    View(r: w.v.r)
}
