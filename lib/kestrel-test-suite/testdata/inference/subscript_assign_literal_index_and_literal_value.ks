// test: execution
// stdlib: true
// expect-exit: 0

// `a(0) = 239` on an `Array[UInt8]`: the subscript is generic over its index,
// so both the index and the value are literals waiting on each other. The
// setter's element type should give the value `UInt8` and the index default
// to `Int64`. Today it reports E109 "expected UInt8 got Int64" on the
// assignment; a typed index (`let i: Int64 = 0; a(i) = 239`) compiles.
// Found writing the TGA encoder.
module Test

@main
func main() -> Int64 {
    var a: [UInt8] = [0, 0];
    a(0) = 239;
    if true { a(1) = 7; }
    Int64(from: a(0)) + Int64(from: a(1)) - 246
}
