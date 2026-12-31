// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-exit: 0

// Each borrowed parameter in an array literal is cloned exactly once and the
// caller keeps its own, also when a later element branches.
module Test

var clones: Int64 = 0;
var drops: Int64 = 0;

struct R: Cloneable {
    var id: Int64
    func clone() -> R { clones += 1; R(id: self.id) }
    deinit { drops += 1; }
}

func two(a: R, b: R) -> Int64 {
    let xs = [a, b];
    xs(0).id * 10 + xs(1).id
}
func branched(a: R, flag: Bool) -> Int64 {
    let xs = [a, if flag { R(id: 7) } else { R(id: 8) }];
    xs(0).id * 10 + xs(1).id
}

func run() -> Int64 {
    let a = R(id: 1);
    let b = R(id: 2);
    if two(a, b) != 12 { return 1 }
    if clones != 2 { return 2 }
    if drops != 2 { return 3 }
    if branched(a, true) != 17 { return 4 }
    if clones != 3 { return 5 }
    if drops != 4 { return 6 }
    0
}

@main
func main() -> Int64 {
    let r = run();
    if r != 0 { return r }
    if drops != 6 { return 7 }
    0
}
