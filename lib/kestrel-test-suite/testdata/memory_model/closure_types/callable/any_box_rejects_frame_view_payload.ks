// test: diagnostics
// stdlib: true

// An `any` box outlives the frame, so its payload must be `Static`: an
// adapter that stores a function view of the frame cannot be erased.
module Test

import std.numeric.Int64
import std.iter.Iterator

struct Wrap[T] where T: not Static { var t: T }
extend Wrap: Iterator {
    type Item = Int64;
    mutating func next() -> Int64? { .None }
}

func leakAdapter() -> any Iterator[Item = Int64] {
    var factor: Int64 = 2;
    let scale: (Int64) -> Int64 = { (x) in x * factor };
    [1, 2, 3].iter().map(as: scale) // ERROR(E107)
}

func leakWrapper() -> any Iterator[Item = Int64] {
    var factor: Int64 = 2;
    let scale: (Int64) -> Int64 = { (x) in x * factor };
    Wrap(t: scale) // ERROR(E107)
}

func localAdapterIsFine() -> Int64 {
    var factor: Int64 = 2;
    let scale: (Int64) -> Int64 = { (x) in x * factor };
    [1, 2, 3].iter().map(as: scale).sum()
}
