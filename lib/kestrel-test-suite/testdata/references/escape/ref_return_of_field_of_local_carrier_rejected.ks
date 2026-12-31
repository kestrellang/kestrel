// test: diagnostics
// stdlib: true

// Returning a reference to a field of a local is rejected even when another
// field of that local holds a reference that outlives the call.
module Test

struct View: not Static { var r: &Int64 }
struct Pair: not Static { var v: View  var n: Int64 }

func fieldRef(o: View) -> &Int64 {
    var w = Pair(v: o, n: 9);
    w.n // ERROR(E494): borrows local
}
func heldRefIsFine(o: View) -> &Int64 {
    var w = Pair(v: o, n: 9);
    w.v.r
}
