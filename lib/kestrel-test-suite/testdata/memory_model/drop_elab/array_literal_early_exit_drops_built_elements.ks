// test: execution
// stdlib: true
// expect-exit: 0

// Leaving an array or dictionary literal half built (`try`, `return`) drops
// the elements already built. They used to be written into the literal's
// buffer one by one, where nothing owned them yet, and leaked.
module Test

var made: Int64 = 0;
var dropped: Int64 = 0;

struct R: Cloneable {
    var id: Int64
    init(id: Int64) { self.id = id; made += 1; }
    func clone() -> R { R(self.id) }
    deinit { dropped += 1; }
}

func make(i: Int64) -> R throws Int64 { if i > 2 { throw i; } R(i) }
func tried(n: Int64) -> Int64 throws Int64 { let xs = [try make(1), try make(2), try make(n)]; xs.count }
func keyed(n: Int64) -> Int64 throws Int64 { let xs = ["a": try make(1), "b": try make(n)]; xs.count }
func returned(n: Int64) -> Int64 { let xs = [R(1), if n == 1 { return 9 } else { R(2) }]; xs.count }

@main
func main() -> Int64 {
    if (tried(0) ?? 0) != 3 { return 1 }
    if (tried(5) ?? 7) != 7 { return 2 }
    if (keyed(0) ?? 0) != 2 { return 3 }
    if (keyed(5) ?? 7) != 7 { return 4 }
    if returned(0) != 2 { return 5 }
    if returned(1) != 9 { return 6 }
    if made != dropped { return 7 }
    0
}
