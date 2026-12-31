// test: execution
// stdlib: true
// expect-stdout: 1\nx\n2\n2\ny\n
//
// A trailing closure still works in a head, but a statement keyword after
// the head's `{ … }` ends the lookahead: the `{` was the body, not a
// closure (#349). `match g(1) { … } if true { … }` used to parse the arms
// as a closure passed to `g`.
module Test

func g(x: Int64) -> Int64? { .Some(x) }

func pick(f: (Int64) -> Bool) -> Int64? { if f(2) { .Some(2) } else { .None } }

@main
func main() -> Int64 {
    match g(1) { .Some(v) => println(v), .None => {} } if true { println("x"); }
    match pick { it > 1 } { .Some(v) => println(v), .None => {} }
    match pick { it > 1 } { .Some(v) => println(v), .None => {} } if true { println("y"); }
    0
}
