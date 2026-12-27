// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-exit: 0

// Digits past the ones that can decide the rounding are counted, not kept,
// so parsing takes linear time and still rounds correctly.

module Test

func digits(byte: UInt8, count: Int64) -> String {
    String(fromUtf8Unchecked: Array[UInt8](repeating: byte, count: count))
}

func parse(text: String) -> Float64 { Float64(parsing: text) ?? Float64.nan }

@main
func main() -> Int64 {
    let zeros = digits(0x30, 1000);

    // 2^53 + 1 is halfway between two floats and rounds to the even one,
    // unless anything nonzero follows, however far away.
    if parse("9007199254740993.\(zeros)") != 9007199254740992.0 { return 1; }
    if parse("9007199254740993.\(zeros)1") != 9007199254740994.0 { return 2; }

    // The dropped digits still count towards the magnitude.
    if parse("1\(zeros)e-1000") != 1.0 { return 3; }
    if parse("0.\(zeros)1e1001") != 1.0 { return 4; }
    if parse("\(digits(0x39, 1000))e-999") != 10.0 { return 5; }

    let even: Float32 = 16777216.0;
    let above: Float32 = 16777218.0;
    if Float32(parsing: "16777217.\(zeros)") != .Some(even) { return 6; }
    if Float32(parsing: "16777217.\(zeros)1") != .Some(above) { return 7; }

    // Took minutes when every digit was kept.
    if parse("0.\(digits(0x37, 1000000))") != 0.7777777777777778 { return 8; }
    0
}
