// test: diagnostics
// stdlib: true

// A call's result may point into an argument that dies with the statement.
// When every argument it could point into is a temporary, storing it in an
// earlier binding is an error. With another candidate left, the signature
// doesn't say which one it is, so the call is allowed.
module Test

struct View: not Static { var r: &String }
struct Bag {
    var s: String
    var view: View { View(r: self.s) }
}

func make() -> String { "a" + "b" }
func makeList() -> [String] { [make()] }
func wrap(s: String) -> View { View(r: s) }
func find(xs: [String], key: String) -> Optional[&String] { xs.first }
func either(a: String, b: String) -> View { View(r: a) }

func rejected(z: String) {
    var v = View(r: z);
    v = wrap(make()); // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
    v = wrap("x"); // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
    v = wrap(z.clone()); // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
    v = wrap(if z == "a" { make() } else { z }); // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
    v = Bag(s: "a").view; // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
    var first: Optional[&String] = .None;
    first = [z].first; // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
    first = find(makeList(), "key"); // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
    var parts = z.split(by: ",");
    parts = make().split(by: ","); // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
}

// A `let` keeps the temporary alive, but only as long as itself.
func throughLet(c: Bool, z: String) {
    var v = View(r: z);
    if c {
        let a = wrap(make());
        v = a; // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
        let b = View(r: make());
        let alias = b;
        v = alias; // ERROR(E509): a reference to a temporary is stored somewhere that outlives it
    }
}

func fine(c: Bool, xs: [String], z: String) {
    var first: Optional[&String] = .None;
    first = find(xs, "key");
    first = find(xs, make());
    var v = View(r: z);
    v = either(z, make());
    v = wrap(xs(0));
    var parts = z.split(by: ",");
    parts = z.trimmed().split(by: ",");
    let kept = wrap(make());
    var same = kept;
    if c { same = kept; }
    println(wrap(make()).r);
    var count = 0;
    count = make().bytes.count;
    var text = "";
    text = [z].first ?? z;
}
