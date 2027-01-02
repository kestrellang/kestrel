// test: diagnostics
// stdlib: true
//
// `.name(...)` for a static member is `Type.name(...)` with the type left out,
// so it gets the same checks: labels, bounds and the return type. They used to
// be skipped: `.make(y: 1, x: 2)` bound by position, and `.count()` read an
// Int64 as a `Big`.
module Test

protocol Named { func label() -> String }

struct Plain { }

struct Big {
    var a: Int64
    var b: Int64

    static var size: Int64 { 2 }
    static func count() -> Int64 { 4242 }
    static func maybe() -> Big? { null }
    static func make(x x: Int64, y y: Int64) -> Big { Big(a: x, b: y) }
    static func named[T](v v: T) -> Big where T: Named { Big(a: 1, b: 1) }
}

struct Box[T] {
    var v: T
    static func convert[U](v v: T, to u: U) -> Box[U] { Box[U](v: u) }
}

func take(big: Big) { }

func run() {
    let a: Big = .make(y: 1, x: 2); // ERROR(E113): wrong argument label
    let b: Big = .count(); // ERROR(E109): type mismatch
    let c: Big = .size; // ERROR(E109): type mismatch
    let d: Big? = .maybe(); // ERROR(E109): type mismatch
    let e: Big = .named(v: Plain()); // ERROR(E107)
    let n: Int64 = 3;
    let f: Box[String] = .convert(v: "a", to: n); // ERROR(E109): type mismatch
    take(.make(1, 2)); // ERROR(E113): wrong argument label
}
