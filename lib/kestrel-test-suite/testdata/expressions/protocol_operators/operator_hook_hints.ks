// test: diagnostics
// stdlib: true
//
// A failed operator-hook conformance names what to write instead, since the
// hook protocols (`Equal`, `Less`, `BitwiseNot`, `FromResidual`) are not
// names users write.
module Test

enum Err { case Bad }
func parse(s: String) -> Int64 throws Err { throw .Bad; }

func eq[T](a: T, b: T) -> Bool { a == b } // ERROR: need 'where T: Equatable'
func lt[T](a: T, b: T) -> Bool { a < b } // ERROR: need 'where T: Comparable'
func neg(b: Bool) -> Bool { !b } // ERROR: negate a Bool with 'not'
func fallback() -> Int64 { let v = try parse("x"); v } // ERROR: drop 'try' and write 'f() ?? fallback'
