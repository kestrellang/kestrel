// test: execution
// stdlib: true
// expect-exit: 0

// An assignment in a loop finds the variable empty on the first pass and filled
// on the next.
module Test

var dropped: Int64 = 0;
struct R: not Copyable {
    var id: Int64
    deinit { dropped += self.id; }
}
func eat(consuming r: R) {}
func everyPass(n: Int64) {
    var x: R;
    var i = 0;
    while i < n { i += 1; x = R(id: i); }
}
func oncePerBreak(n: Int64) {
    var x: R;
    loop { x = R(id: 1); break; }
    if x.id != 1 { dropped = 100; }
}
func continues(n: Int64) {
    var x: R;
    var i = 0;
    outer: while i < n {
        i += 1;
        loop {
            x = R(id: i);
            if i == 2 { continue outer; }
            eat(x);
            break;
        }
    }
}

@main
func main() -> Int64 {
    everyPass(3);
    if dropped != 6 { return 1 }
    dropped = 0;
    oncePerBreak(3);
    if dropped != 1 { return 2 }
    dropped = 0;
    continues(3);
    if dropped != 6 { return 3 }
    dropped = 0;
    0
}
