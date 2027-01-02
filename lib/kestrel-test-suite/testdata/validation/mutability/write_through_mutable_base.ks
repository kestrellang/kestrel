// test: execution
// stdlib: true
// expect-exit: 0
// expect-stdout: 5\n6\n7\n8\n9\n10
//
// The accepted side of `write_through_immutable_base_rejected`: a `var`, a
// `mutating` receiver, a `&mutating` reference, a module-level `var`, a
// temporary, and storage behind a temporary pointer.
module Test

struct In { var x: Int64 }

struct S {
    var arr: [In]
    var rows: [[In]]
    mutating func write(x: Int64) { self.arr(0).x = x; }
}

var global: In = In(x: 0);

func make() -> S { S(arr: [In(x: 1)], rows: [[In(x: 1)]]) }

@main
func main() -> Int64 {
    var s = make();
    s.arr(0).x = 5;
    println(s.arr(0).x);
    s.rows(0)(0).x = 6;
    println(s.rows(0)(0).x);
    s.write(7);
    println(s.arr(0).x);
    let r = &mutating s;
    r.arr(0).x = 8;
    println(r.arr(0).x);
    global.x = 9;
    println(global.x);
    make().arr(0).x = 1;

    var cell = In(x: 0);
    let p = Pointer[In](to: cell);
    unsafe { p.offset(by: 0).value.x = 10; }
    println(cell.x);
    0
}
