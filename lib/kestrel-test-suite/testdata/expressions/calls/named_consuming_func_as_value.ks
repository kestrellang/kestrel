// test: execution
// stdlib: true
// expect-exit: 0

// Calling a named `consuming` function through a function value gives it its
// own copy of a `Cloneable` argument: the caller only lends the argument to a
// closure call. The thunk used to hand the lent value over uncopied, so the
// function and the caller both dropped it (a double free).
module Test

var drops: Int64 = 0;
var clones: Int64 = 0;

struct R: Cloneable {
    var id: Int64
    func clone() -> R { clones += 1; R(id: self.id) }
    deinit { drops += 1; }
}

func eat(consuming r: R) -> Int64 { r.id }

func run() -> Int64 {
    let r = R(id: 3);
    let f = eat;
    f(r)
}

@main
func main() -> Int64 {
    if run() != 3 { return 1 }
    if drops != clones + 1 { return 2 }
    0
}
