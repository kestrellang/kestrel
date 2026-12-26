// test: diagnostics
// stdlib: true

// A `&mutating` field is filled under the rules for a `mutating` argument.
module Test

struct R { var id: Int64 }
struct Edit: not Static {
    var r: &mutating R
    init(k: R) { self.r = k; } // ERROR(E203)
}
