// test: execution
// stdlib: true
// expect-exit: 0

// A `var` declared without a value is empty: its first assignment drops nothing
// and every later one drops what is there.
module Test

var dropped: Int64 = 0;
struct R: not Copyable {
    var id: Int64
    deinit { dropped += self.id; }
}
func twice(n: Int64) {
    var x: R;
    x = R(id: 1);
    x = R(id: 2);
}
func neverAssigned(n: Int64) {
    var x: R;
}
func oneBranch(n: Int64) {
    var x: R;
    if n > 5 { x = R(id: 1); }
    x = R(id: 10);
}
func bothBranches(n: Int64) {
    var x: R;
    if n > 5 { x = R(id: 1); } else { x = R(id: 2); }
    x = R(id: 10);
}

@main
func main() -> Int64 {
    twice(3);
    if dropped != 3 { return 1 }
    dropped = 0;
    neverAssigned(3);
    if dropped != 0 { return 2 }
    dropped = 0;
    oneBranch(3);
    if dropped != 10 { return 3 }
    dropped = 0;
    bothBranches(3);
    if dropped != 12 { return 4 }
    dropped = 0;
    0
}
