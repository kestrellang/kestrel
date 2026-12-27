// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, Syntax: the boxed closure
// kinds are spelled with the `any` holder in every type position — parameter,
// field, return type, `let` annotation and generic argument.
module Test

import std.numeric.Int64
import std.collections.Array

struct Button {
    let onClick: any () -> Int64
}

func makeCounter(start: Int64) -> any mutating () -> Int64 {
    var count = start;
    { count = count + 1; count }
}

func runOnce(consuming f: any consuming () -> Int64) -> Int64 { f() }

func callTwice(mutating f: any mutating () -> Int64) -> Int64 { f() + f() }

@main
func main() -> lang.i64 {
    var next = makeCounter(10);
    if next() != 11 { return 1; }
    var alias = next;
    if alias() != 12 { return 2; }
    if callTwice(next) != 27 { return 3; }

    let b = Button(onClick: { 5 });
    if b.onClick() != 5 { return 4; }

    let k: any () -> Int64 = { 7 };
    var fns = Array[any () -> Int64]();
    fns.append(k);
    var total = 0;
    for f in fns { total = total + f(); }
    if total != 7 { return 5; }

    if runOnce({ 41 + 1 }) != 42 { return 6; }
    0
}
