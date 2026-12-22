// test: diagnostics
// stdlib: true

// A `mutating` argument must be a mutable place wherever it goes: an init's
// parameter, a `&mutating` field, or a `&mutating` payload. Only functions and
// methods were checked, so an init could change a `let`.
module Test

struct R { var id: Int64  mutating func bump() { self.id += 1; } }
struct Uses {
    var n: Int64
    init(mutating r: R) { r.bump(); self.n = r.id; }
}
struct Edit: not Static { var r: &mutating R }
enum Write: not Static { case One(&mutating R) }

func test() {
    let fixed = R(id: 1);
    let a = Uses(fixed); // ERROR(E203): cannot pass immutable binding 'fixed' to 'mutating' parameter
    let b = Edit(r: fixed); // ERROR(E203): cannot pass immutable binding 'fixed' to 'mutating' parameter
    let c = Write.One(fixed); // ERROR(E203): cannot pass immutable binding 'fixed' to 'mutating' parameter
    var open = R(id: 1);
    let d = Uses(open);
    let e = Edit(r: open);
    let f = Write.One(open);
}
