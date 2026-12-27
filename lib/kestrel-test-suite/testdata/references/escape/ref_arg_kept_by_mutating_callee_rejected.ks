// test: diagnostics
// stdlib: true

// A callee may store a `&T` argument in what it can write, so that must not
// outlive the argument.
module Test

struct View: not Static {
    var r: &Int64
    mutating func point(at r: &Int64) { self = View(r: r); }
}
struct Loop: not Static {
    var v: View
    var n: Int64
    mutating func point(at r: &Int64) { self.v = View(r: r); }
}
func point(mutating v: View, at r: &Int64) { v = View(r: r); }

func inner(c: Bool) {
    let z = 1;
    var v = View(r: z);
    var w = View(r: z);
    if c {
        let k = 5;
        point(v, at: k); // ERROR(E509): a reference to 'k' is stored somewhere that outlives 'k'
        let j = 5;
        w.point(at: j); // ERROR(E509): a reference to 'j' is stored somewhere that outlives 'j'
    }
}

func temporary() {
    let z = 1;
    var v = View(r: z);
    v.point(at: z + 1); // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
}

func forwarded(mutating v: View) {
    let k = 5;
    v.point(at: k); // ERROR(E509)
}

func itself() {
    let z = 1;
    var l = Loop(v: View(r: z), n: 2);
    l.point(at: l.n); // ERROR(E513): cannot store a reference to 'l.n' inside 'l' itself
}

struct Built: not Static {
    var v: View
    init(r: &Int64) {
        self.v = View(r: r);
        let k = 5;
        self.point(at: k); // ERROR(E509)
    }
    mutating func point(at r: &Int64) { self.v = View(r: r); }
}
