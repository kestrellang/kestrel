// test: diagnostics
// stdlib: true

// `View(r: k)` borrows `k` just as `View(r: &k)` would, so storing it in an
// outer binding is the same mistake.
module Test

struct View: not Static { var r: &Int64 }
struct Text: not Static { var r: &String }
struct Pair[T]: not Static where T: not Static { var t: T }
struct Slot: not Static {
    var v: View
    subscript(i: Int64) -> View { get { self.v } set { self.v = newValue; } }
}

func scopes(c: Bool) {
    let z = 1;
    var v = View(r: z);
    var o: Optional[&Int64] = .Some(z);
    var p = Pair[&Int64](t: z);
    var s = Slot(v: v);
    if c {
        let a = 5;
        v = View(r: a); // ERROR(E509): a reference to 'a' is stored somewhere that outlives 'a'
        let b = 5;
        o = .Some(b); // ERROR(E509): a reference to 'b' is stored somewhere that outlives 'b'
        let d = 5;
        p = Pair[&Int64](t: d); // ERROR(E509): a reference to 'd' is stored somewhere that outlives 'd'
        let e = 5;
        s(0) = View(r: e); // ERROR(E509): a reference to 'e' is stored somewhere that outlives 'e'
    }
}

func temporary(z: String) {
    var t = Text(r: z);
    t = Text(r: "a" + "b"); // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
}
