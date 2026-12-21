// test: diagnostics
// stdlib: true

// docs/plans/closure-types/closure-types-design.md, "There is no consuming
// view": a one-shot closure moves its captures out, so it cannot borrow them
// from the frame. The bare spelling is rejected and points at `any consuming`.
module Test

func runOnce(consuming f: consuming () -> ()) { f() } // ERROR(E813): a consuming closure cannot be a view; write 'any consuming (…) -> …' to box it

func main() -> lang.i64 { 0 }
