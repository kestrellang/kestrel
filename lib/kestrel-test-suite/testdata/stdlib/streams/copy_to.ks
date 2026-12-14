// test: execution
// stdlib: true

module Test

import std.streams.(Buffer, Cursor, Readable)

@main
func main() -> lang.i64 {
    var input = Cursor(bytes: Array[UInt8](repeating: 65, count: 8193));
    var output = Buffer();
    if input.copy(to: output).unwrap() != 8193 { return 1 }
    if input.copy(to: output).unwrap() != 0 { return 2 }
    if output.count != 8193 or output.asSlice()(8192) != 65 { return 3 }
    0
}
