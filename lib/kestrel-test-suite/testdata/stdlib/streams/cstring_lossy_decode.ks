// test: execution
// stdlib: true
// expect-stdout: true 5 3\nplain\n

module Test

import std.ffi.(CString)

// C strings (file names, environment values) aren't always UTF-8.
// `String(from: CString)` used to copy the bytes unchecked, making an
// invalid String; now invalid bytes become U+FFFD.
@main
func main() {
    let bytes: Array[UInt8] = [0x61, 0xFF, 0x62, 0];
    let s = String(from: CString(raw: bytes.asUnsafeSlice().pointer));
    println("\(s == "a\u{FFFD}b") \(s.bytes.count) \(s.chars.count)");
    let plain = "plain".toCString();
    println(String(from: plain));
    plain.free();
}
