// test: execution
// stdlib: true
// expect-exit: 0

module Test

// The padded block of "abc" (FIPS 180-4 example). Where the build has no
// SHA-256 instructions, this just has to compile.

func hasInstructions() -> Bool { if lang.sha256_instructions() { true } else { false } }

@main
func main() -> Int64 {
    if not hasInstructions() { return 0; }
    var state: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    ];
    var block: [UInt8] = [0x61, 0x62, 0x63, 0x80];
    block.append(contentsOf: Array[UInt8](repeating: 0, count: 59));
    block.append(24);
    unsafe lang.sha256_block(state.asUnsafeSlice().pointer.asRaw().raw, block.asUnsafeSlice().pointer.asRaw().raw);
    if state != [
        0xba7816bf, 0x8f01cfea, 0x414140de, 0x5dae2223, 0xb00361a3, 0x96177a9c, 0xb410ff61, 0xf20015ad
    ] { return 1; }
    0
}
