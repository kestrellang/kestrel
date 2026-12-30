// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-exit: 0
//
// `T.make` as a function value whose requirement borrows heap arguments
// (a String and an Array). The value is a generic thunk around the witness
// call: it must borrow each argument for the call and drop it once, so the
// heap buffers are neither leaked nor freed twice across repeated calls.
module Test

protocol Make {
    static func make(name: String, parts: [Int64]) -> Self
    func size() -> Int64
}

struct A: Make {
    var v: Int64
    static func make(name: String, parts: [Int64]) -> A { A(v: name.bytes.count + parts.count) }
    func size() -> Int64 { self.v }
}

func build[T](n: Int64) -> Int64 where T: Make {
    let f = T.make;
    var total: Int64 = 0;
    for i in 0..<n {
        total = total + f("item-\(i)", [i, i, i]).size();
    }
    total
}

@main
func main() -> Int64 {
    // "item-0".."item-9" are 6 bytes each, plus 3 parts: 9 per call.
    if build[A](10) != 90 { return 1 }
    0
}
