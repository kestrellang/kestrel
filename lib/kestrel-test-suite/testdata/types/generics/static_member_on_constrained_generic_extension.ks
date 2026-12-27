// test: execution
// stdlib: true
// expect-exit: 0

// A static member read as `Array[Int64].k` keeps the type args written there.
module Test

protocol D { static var k: Int64 { get } }
extend Int64: D { static var k: Int64 { 1 } }
extend Array[T]: D where T: D { static var k: Int64 { T.k + 10 } }

@main
func main() -> Int64 {
    if Array[Int64].k != 11 { return 1 }
    if Array[Array[Int64]].k != 21 { return 2 }
    0
}
