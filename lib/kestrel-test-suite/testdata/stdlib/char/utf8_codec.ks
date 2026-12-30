// test: execution
// stdlib: true
// backends: cranelift,llvm

module Test

@main
func main() -> lang.i64 {
    var bytes = Array[UInt8](repeating: 0, count: 10);
    if 'A'.encodeUtf8(into: bytes.asMutableSlice()) != .Some(1) { return 1 }
    if 'é'.encodeUtf8(into: bytes.asMutableSlice(), at: 1) != .Some(2) { return 2 }
    if '中'.encodeUtf8(into: bytes.asMutableSlice(), at: 3) != .Some(3) { return 3 }
    if '😀'.encodeUtf8(into: bytes.asMutableSlice(), at: 6) != .Some(4) { return 4 }
    if '😀'.encodeUtf8(into: bytes.asMutableSlice(), at: 7).isSome { return 5 }
    if 'x'.encodeUtf8(into: bytes.asMutableSlice(), at: -1).isSome { return 6 }
    if String(fromUtf8: bytes.asSlice()) != .Some("Aé中😀") { return 7 }
    if Char(fromUtf8: bytes.asSlice()) != .Some('A') { return 8 }
    if Char(fromUtf8: "hé".bytes, at: 1) != .Some('é') { return 9 }
    if Char(fromUtf8: bytes.asSlice(), at: 3) != .Some('中') { return 10 }
    if Char(fromUtf8: bytes.asSlice(), at: 6) != .Some('😀') { return 11 }
    if Char(fromUtf8: bytes.asSlice(), at: -1).isSome { return 12 }
    if Char(fromUtf8: bytes.asSlice(), at: 10).isSome { return 13 }
    if Char(fromUtf8: bytes.asSlice(), at: 2).isSome { return 14 }

    // Overlong encodings, surrogate, out-of-range scalar, truncated sequence.
    let bad: Array[UInt8] = [0xC0, 0x80, 0xE0, 0x80, 0x80, 0xED, 0xA0, 0x80,
                            0xF4, 0x90, 0x80, 0x80, 0xF0, 0x80, 0x80, 0x80, 0xC2];
    for i in 0..<bad.count {
        if Char(fromUtf8: bad.asSlice(), at: i).isSome { return 15 }
    }
    if '\r'.graphemeBreakProperty != .CR { return 16 }
    if '\u{200D}'.graphemeBreakProperty != .ZWJ { return 17 }
    0
}
