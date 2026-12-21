// Decodes cases from stdin for differential.js, which compares the output
// against another WHATWG implementation (Node's TextDecoder).
//
// Each input line is "<label> <hex bytes>"; each output line is the hex of
// the decoded UTF-8, or "?" for an unknown label.

module encoding_tests_differential

import encoding.(Charset, Hex)

@main
func main() {
    loop {
        guard let .Ok(some line) = readLine() else { break; }
        let bytes = line.toBytes();
        var space: Int64 = 0;
        while space < bytes.count and bytes(space) != 0x20 { space += 1; }
        if space == bytes.count { continue; }
        let label = String(fromUtf8Unchecked: bytes(0..<space));
        let digits = String(fromUtf8Unchecked: bytes((space + 1)..));
        guard let some charset = Charset(label: label) else { print("?\n"); continue; }
        guard let .Ok(input) = Hex.decode(digits) else { print("?\n"); continue; }
        print("\(Hex.encode(charset.decode(input).toBytes()))\n");
    }
}
