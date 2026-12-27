// test: execution
// stdlib: true
// expect-exit: 0

// Assigning to a global or a `static var` drops the value it held.
module Test

var made: Int64 = 0;
var dropped: Int64 = 0;

struct R: Cloneable {
    var id: Int64
    init(id: Int64) { self.id = id; made += 1; }
    func clone() -> R { R(self.id) }
    deinit { dropped += 1; }
}

struct Box { static var held: R = R(1) }
var global: R = R(1);

@main
func main() -> Int64 {
    global = R(2);
    global = R(3);
    if dropped != 2 { return 1 }
    Box.held = R(2);
    if dropped != 3 { return 2 }
    if global.id + Box.held.id != 5 { return 3 }
    0
}
