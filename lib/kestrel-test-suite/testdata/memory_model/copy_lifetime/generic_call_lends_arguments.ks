// test: execution
// stdlib: true
// expect-exit: 0

// Calling a value through a function-type bound lends its arguments, as a
// call through a function value does. Packing them into the call's argument
// tuple used to clone each one.
module Test

var clones: Int64 = 0;

struct R: Cloneable {
    var id: Int64
    func clone() -> R { clones += 1; R(id: self.id) }
}

func call[F](r: R, f: F) -> Bool where F: (R) -> Bool { f(r) }
func pair[F](a: R, b: R, f: F) -> Int64 where F: (R, R) -> Int64 { f(a, b) }

@main
func main() -> Int64 {
    if not call(R(id: 7), { it.id > 5 }) { return 1 }
    if clones != 0 { return 2 }
    if pair(R(id: 1), R(id: 2), { a, b in a.id * 10 + b.id }) != 12 { return 3 }
    if clones != 0 { return 4 }
    let xs = [R(id: 1), R(id: 9), R(id: 8)];
    clones = 0;
    if xs.iter().filter(where: { it.id > 5 }).count() != 2 { return 5 }
    // The iterator itself yields owned elements: one clone each.
    if clones != 3 { return 6 }
    0
}
