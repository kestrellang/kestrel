// test: execution
// stdlib: true
// expect-exit: 0

// docs/plans/closure-types/closure-types-design.md, capture rule: a literal
// passed to a `some` parameter has its own type but captures by reference,
// so a `some mutating` literal writes back to the caller's variable.
module Test

import std.numeric.Int64

func apply(f: some (Int64) -> Int64, x: Int64) -> Int64 { f(x) }
func each(mutating f: some mutating (Int64) -> (), n: Int64) {
    var i = 0;
    while i < n {
        f(i);
        i = i + 1;
    }
}

@main
func main() -> lang.i64 {
    let k = 3;
    if apply({ it * k }, 4) != 12 { return 1; }
    var total = 0;
    each({ total = total + it; }, 5);
    if total != 10 { return 2; }
    0
}
