// test: diagnostics
// stdlib: true

// docs/plans/closure-types/closure-types-design.md, Error cases: the old
// `escaping` kind is a syntax error whose message names the replacement.
module Test

func store(f: escaping () -> ()) { } // ERROR(E812): the 'escaping' closure kind was removed; write 'any (…) -> …' for a boxed closure

func main() -> lang.i64 { 0 }
