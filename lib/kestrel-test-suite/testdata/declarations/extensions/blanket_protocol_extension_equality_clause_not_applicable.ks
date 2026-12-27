// test: diagnostics
// stdlib: true

// A conformer whose binding does not match the blanket extension's equality
// clause gets neither the conformance nor its members, and no E454/E455.
module Test

import std.numeric.Int64

protocol Src { type Ret; func ret() -> Ret }
protocol Named { func name() -> Int64 }
extend Src: Named where Ret = Int64 { public func name() -> Int64 { 7 } }

struct Yes: Src { type Ret = Int64  func ret() -> Int64 { 1 } }
struct No: Src { type Ret = ()  func ret() -> () { () } }

func use() -> Int64 {
    let a = Yes();
    let b = No();
    a.name() + b.name() // ERROR(E102): no member 'name'
}
