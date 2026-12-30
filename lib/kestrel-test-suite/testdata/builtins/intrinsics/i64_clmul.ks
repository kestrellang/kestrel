// test: execution
// stdlib: true
// expect-exit: 0

module Test

func hasInstructions() -> Bool { if lang.aes_instructions() { true } else { false } }

/// The same product, one bit at a time.
func product(a: UInt64, b: UInt64) -> (UInt64, UInt64) {
    var low: UInt64 = 0;
    var high: UInt64 = 0;
    for i in 0..<64 {
        if (b >> i) & 1 == 0 { continue; }
        low = low ^ (a << i);
        if i > 0 { high = high ^ (a >> (64 - i)); }
    }
    (low, high)
}

@main
func main() -> Int64 {
    if not hasInstructions() { return 0; }
    let values: [UInt64] = [0, 1, 3, 0x8000000000000000, 0xffffffffffffffff, 0x0123456789abcdef, 0xfedcba9876543210];
    for a in values {
        for b in values {
            let (low, high) = product(a, b);
            if UInt64(raw: lang.i64_clmul_low(a.raw, b.raw)) != low { return 1; }
            if UInt64(raw: lang.i64_clmul_high(a.raw, b.raw)) != high { return 2; }
        }
    }
    0
}
