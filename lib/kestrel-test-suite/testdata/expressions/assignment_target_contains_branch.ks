// test: execution
// stdlib: true
// expect-exit: 0
// expect-stdout: 4\n20\n5\n6\n30\nzzy\n1\ndone
//
// An assignment's value is computed before its target, so an `if` or `match`
// inside the target runs while the value is held. That was an internal
// compiler error.
module Test

struct S { var x: Int64 }
struct Grid {
    var a: Int64
    var b: Int64
    subscript(i: Int64) -> Int64 {
        get { if i == 0 { self.a } else { self.b } }
        set { if i == 0 { self.a = newValue } else { self.b = newValue } }
    }
}

func make() -> S { S(x: 1) }

func run(c: Bool) {
    var a = [1, 20];
    a(if c { 0 } else { 1 }) = 4;
    println(a(0));
    println(a(1));

    var s = [S(x: 1), S(x: 2)];
    s(match c { true => 1, false => 0 }).x = 5;
    println(s(1).x);

    var g = Grid(a: 1, b: 2);
    g(if c { 1 } else { 0 }) = 6;
    println(g.b);
    g(if c { 0 } else { 1 }) = if c { 30 } else { 40 };
    println(g.a);

    var t = ["p", "q"];
    let z = "zz";
    t(if c { 0 } else { 1 }) = z + "y";
    println(t(0));

    // A branch's value is a temporary, like a call result.
    var o = S(x: 1);
    (if c { o } else { make() }).x = 4;
    (match c { true => make(), false => make() }).x = 4;
    (if c { (1, 2) } else { (3, 4) }).0 = 4;
    println(o.x);
}

@main
func main() -> Int64 {
    run(true);
    println("done");
    0
}
