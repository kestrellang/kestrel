// test: execution
// stdlib: true
// expect-exit: 0

// A value moved out in a loop is not dropped again by the assignment that refills
// the variable on the next pass.
module Test

var dropped: Int64 = 0;
struct R: not Copyable {
    var id: Int64
    deinit { dropped += self.id; }
}
func eat(consuming r: R) {}
func moveAfterAssign(n: Int64) {
    var x: R;
    var i = 0;
    loop {
        if i == n { return; }
        i += 1;
        x = R(id: i);
        eat(x);
    }
}
func moveOnOnePath(n: Int64) {
    var x = R(id: 100);
    var i = 0;
    while i < n {
        i += 1;
        if i == 2 { eat(x); x = R(id: 1000); } else { x = R(id: i); }
    }
}
func firstValueReplaced(n: Int64) {
    var x = R(id: 100);
    var i = 0;
    while i < n { i += 1; x = R(id: i); eat(x); x = R(id: 10); }
}

@main
func main() -> Int64 {
    moveAfterAssign(3);
    if dropped != 6 { return 1 }
    dropped = 0;
    moveOnOnePath(3);
    if dropped != 1104 { return 2 }
    dropped = 0;
    firstValueReplaced(3);
    if dropped != 136 { return 3 }
    dropped = 0;
    0
}
