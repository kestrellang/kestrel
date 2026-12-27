// test: diagnostics
// stdlib: true

// What a `mutating` parameter or receiver keeps stays with the caller, so a
// reference stored there must outlive the call.
module Test

struct View: not Static { var r: &Int64 }
struct Text: not Static { var r: &String }
struct Holder: not Static {
    var v: View
    mutating func viaField() {
        let k = 5;
        self.v = View(r: k); // ERROR(E509): a reference to 'k' is stored somewhere that outlives 'k'
    }
    mutating func viaTemporary(n: Int64) {
        self.v = View(r: n + 1); // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
    }
}

func viaParam(mutating v: View) {
    let k = 5;
    v = View(r: k); // ERROR(E509)
}

func viaOptional(mutating v: Optional[&Int64]) {
    let k = 5;
    v = .Some(k); // ERROR(E509)
}

func viaTuple(mutating t: (View, Int64)) {
    let k = 5;
    t.0 = View(r: k); // ERROR(E509)
}

func viaBinding(mutating v: View) {
    let k = 5;
    let t = View(r: k);
    v = t; // ERROR(E509)
}

// The caller can't tell that `v` keeps a parameter lent as a plain `T`.
func plainParam(mutating v: View, n: Int64) {
    v = View(r: n); // ERROR(E509): a reference to 'n' is stored somewhere that outlives 'n'
}

func consumedParam(mutating v: View, consuming n: Int64) {
    v = View(r: n); // ERROR(E509)
}

func closure() {
    let z = 1;
    var v = View(r: z);
    var f: mutating () -> () = {
        let k = 5;
        v = View(r: k); // ERROR(E509)
    };
    f();
}
