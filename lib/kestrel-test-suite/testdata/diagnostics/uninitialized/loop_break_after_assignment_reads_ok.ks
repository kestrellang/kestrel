// test: diagnostics
// stdlib: true

// The only way out of the loop is past the assignment, so `x` is set after it.
// A read on a path that skips the assignment is still an error.
module Test

func afterBreak() -> Int64 {
    var x: Int64;
    loop { x = 1; break; }
    x
}
func skipped(c: Bool) -> Int64 {
    var x: Int64;
    loop {
        if c { break; }
        x = 1;
        break;
    }
    x // ERROR(E004): access to uninitialized variable 'x'
}
