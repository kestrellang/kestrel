// test: diagnostics
// stdlib: true

// `|` for `or`, and a constant in a range pattern: one error each. The
// constant used to parse as a catch-all binding of `Int64`, so the next
// arm got a bogus E306 "unreachable pattern".
module Test

enum Tok {
    case Op(Char)
    case Num(Int64)
}

func f(t: Tok) -> Int64 {
    match t { .Op('+') | .Op('-') => 1, .Op(_) => 2, .Num(n) => n } // ERROR(E800): separated by `or`, not `|`
}

func g(n: Int64) -> Int64 {
    match n { Int64.minValue..<0 => 1, _ => 0 } // ERROR(E808): a pattern can only match literals
}
