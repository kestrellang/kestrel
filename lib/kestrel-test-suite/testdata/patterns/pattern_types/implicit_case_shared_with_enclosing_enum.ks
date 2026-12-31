// test: execution
// stdlib: true
// expect-exit: 0

// `.One` in a pattern names a case of the scrutinee's enum, also inside the
// methods of another enum that has a case `One` too.

module Test

enum Kind {
    case One
    case Two
}

enum Number {
    case One(Int64)
    case Two(Int64)

    static func of(kind: Kind) -> Number {
        match kind {
            .One => .One(1),
            .Two => .Two(2)
        }
    }

    func matches(kind: Kind) -> Bool {
        match self {
            .One(_) => match kind { .One => true, .Two => false },
            .Two(_) => match kind { .One => false, .Two => true }
        }
    }
}

@main
func main() -> Int64 {
    guard let .Two(n) = Number.of(.Two) else { return 1; }
    if n != 2 { return 2; }
    if not Number.of(.One).matches(.One) { return 3; }
    if Number.of(.One).matches(.Two) { return 4; }
    0
}
