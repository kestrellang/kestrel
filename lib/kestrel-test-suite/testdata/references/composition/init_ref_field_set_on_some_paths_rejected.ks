// test: diagnostics
// stdlib: true

// Setting a reference field and writing through it are different operations, so
// an assignment that would do one or the other depending on the path is an error.
module Test

struct R { var id: Int64  mutating func bump() { self.id += 1; } }
struct Edit: not Static {
    var r: &mutating R
    init(branch a: &mutating R, c: Bool) {
        if c { self.r = a; }
        self.r = a; // ERROR(E215): cannot tell whether this sets reference field 'r' or writes through it
    }
    init(repeated a: &mutating R, n: Int64) {
        var i = 0;
        loop {
            self.r = a; // ERROR(E215): cannot tell whether this sets reference field 'r' or writes through it
            i += 1;
            if i == n { break; }
        }
    }
    init(bothArms a: &mutating R, c: Bool) {
        if c { self.r = a; } else { self.r = a; }
        self.r = R(id: 3);
    }
}
