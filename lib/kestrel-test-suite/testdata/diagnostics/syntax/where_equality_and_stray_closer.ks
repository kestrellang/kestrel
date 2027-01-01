// test: diagnostics
// stdlib: true

// Two slips with one error each: `==` in a where clause (which used to also
// cost the function its body, E623) and a stray `)` after a block's value
// (which used to read as a missing `;`, plus E001 for the lost value).
module Test

protocol Stack { type Elem }

func drain[S](s: S) -> Int64 where S: Stack, S.Elem == Int64 { 0 } // ERROR(E800): a type equality is written with `=`, not `==`

struct C { var s: String }

func f(c: C) -> C { C(s: c.s.clone())) } // ERROR(E800): unmatched `)`
