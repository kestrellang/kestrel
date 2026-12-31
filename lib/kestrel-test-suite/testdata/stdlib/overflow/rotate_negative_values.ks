// test: execution
// stdlib: true

// A rotate moves the bit pattern, so a set sign bit re-enters once instead of
// filling the vacated bits.
module Test

@main
func main() -> lang.i64 {
    let a: Int8 = -128;
    if a.rotateLeft(by: 1) != 1 { return 1 }
    if a.rotateRight(by: 1) != 64 { return 2 }
    let b: Int16 = -32768;
    if b.rotateLeft(by: 1) != 1 { return 3 }
    if b.rotateRight(by: 15) != 1 { return 4 }
    let c: Int32 = -2;
    if c.rotateRight(by: 1) != 2147483647 { return 5 }
    if Int64.minValue.rotateLeft(by: 4) != 8 { return 6 }
    // Every value and distance agrees with the unsigned rotate.
    for i in -128..=127 {
        let s = Int8(truncating: i);
        let u = UInt8(truncating: i);
        for n in 0..<8 {
            if UInt8(truncating: s.rotateLeft(by: n)) != u.rotateLeft(by: n) { return 7 }
            if UInt8(truncating: s.rotateRight(by: n)) != u.rotateRight(by: n) { return 8 }
        }
    }
    0
}
