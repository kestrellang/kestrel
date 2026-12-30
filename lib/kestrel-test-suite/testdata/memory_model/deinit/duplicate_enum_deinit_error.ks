// test: diagnostics
// stdlib: false

module Test

@builtin(.Copyable)
protocol Copyable {}

enum D: not Copyable {
    case a
    deinit { }
    deinit { } // ERROR: enum `D` already has a deinit
}
