// test: diagnostics
// stdlib: true

// Storing a reference (or a view closure) into a value inside that same
// value is E513: the reference names the value's current storage, so the
// first move or copy leaves it dangling.
module Test

import std.numeric.(Int64)

struct Frame {
    var n: Int64;
    var r: Optional[&Int64];
    mutating func step() {
        let x = &self.n;
        self.r = .Some(x); // ERROR(E513): cannot store a reference to 'self.n' inside 'self' itself
    }
}

struct ViewFrame {
    var k: Int64;
    var f: Optional[(Int64) -> Int64];
    mutating func setup() {
        self.f = .Some({ it * self.k }); // ERROR(E513)
    }
}

func local() {
    var f = Frame(n: 7, r: .None);
    let x = &f.n;
    f.r = .Some(x); // ERROR(E513)
}
