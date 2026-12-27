// test: diagnostics
// stdlib: true

// The hidden `Item` of an opaque return exposes nothing beyond its bounds.
module Test

import std.numeric.Int64

protocol Src { type Item; func fetch() -> Item }
struct W { var n: Int64; func show() -> Int64 { self.n } }
struct C: Src { type Item = W  func fetch() -> W { W(n: 4) } }
func mk() -> some Src { C() }

func use() -> Int64 {
    let o = mk();
    let v = o.fetch();
    v.show() // ERROR(E102): no member 'show'
}
