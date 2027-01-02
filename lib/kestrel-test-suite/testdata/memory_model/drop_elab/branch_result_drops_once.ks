// test: execution
// stdlib: true
// expect-exit: 0
// expect-stdout: 1\ndrop 1\n2\ndrop 2\n3\ndrop 3\ndrop 4\n5\ndrop 5
//
// The accepted side of `branch_result_moves_its_source_rejected`: a local
// moved out of a branch is dropped once, on either path.
module Test

struct NC: not Copyable {
    var v: Int64
    deinit { println("drop \(self.v)") }
}

func eat(consuming n: NC) { println(n.v); }

func arg(c: Bool) {
    let n = NC(v: 1);
    eat(if c { n } else { NC(v: 2) });
}

func rebind(c: Bool) {
    var n = NC(v: 3);
    n = if c { n } else { NC(v: 9) };
    println(n.v);
}

func refill(c: Bool) {
    var n = NC(v: 4);
    let t = match c { true => n, false => NC(v: 9) };
    deinit t;
    n = NC(v: 5);
    println(n.v);
}

@main
func main() -> Int64 {
    arg(true);
    let m = NC(v: 2);
    eat(match false { true => NC(v: 9), false => m });
    rebind(true);
    refill(true);
    0
}
