// Helpers shared by the encoding check programs.

module encoding_tests_support

import std.streams.(Buffer, Readable, Writable, Transform)

/// Prints one PASS or FAIL line.
public func check(name: String, passed: Bool) {
    if passed { print("PASS \(name)\n"); } else { print("FAIL \(name)\n"); }
}

/// Prints PASS if `got == want`, else FAIL with both.
public func checkText(name: String, got: String, want: String) {
    if got == want {
        print("PASS \(name)\n");
    } else {
        print("FAIL \(name)\n  got  \(got)\n  want \(want)\n");
    }
}

/// A reader that hands out at most `step` bytes per read, to exercise
/// every split of the input.
public struct Trickle: Readable {
    var bytes: Array[UInt8];
    var position: Int64;
    let step: Int64;

    public init(bytes: Array[UInt8], step: Int64) {
        self.bytes = bytes;
        self.position = 0;
        self.step = step;
    }

    public mutating func read(mutating into buf: Slice[UInt8]) -> Result[Int64, IoError] {
        var n = self.bytes.count - self.position;
        if n > self.step { n = self.step; }
        if n > buf.count { n = buf.count; }
        buf(0..<n).assign(from: self.bytes(self.position..<(self.position + n)));
        self.position = self.position + n;
        .Ok(n)
    }
}

/// Reads `input` through `transform`, `step` bytes per inner read, into a
/// buffer of `chunk` bytes per outer read.
public func readThrough[T](consuming transform: T, input: Array[UInt8], step: Int64, chunk: Int64) -> Result[Array[UInt8], IoError] where T: Transform, T: not Copyable {
    var reader = Trickle(input, step).transformed(by: transform);
    var out = Array[UInt8]();
    var buffer = Array[UInt8](repeating: 0, count: chunk);
    loop {
        let n = try reader.read(into: buffer.asMutableSlice());
        if n == 0 { break; }
        out.append(contentsOf: buffer(0..<n));
    }
    .Ok(out)
}

/// Writes `input` through `transform`, `step` bytes per write.
public func writeThrough[T](consuming transform: T, input: Array[UInt8], step: Int64) -> Result[Array[UInt8], IoError] where T: Transform, T: not Copyable {
    var writer = Buffer().transformed(by: transform);
    var start: Int64 = 0;
    while start < input.count {
        var end = start + step;
        if end > input.count { end = input.count; }
        try writer.writeAll(from: input(start..<end));
        start = end;
    }
    let buffer = try writer.finish();
    .Ok(buffer.toArray())
}

/// The bytes, or an empty array after printing the error as a FAIL.
public func bytesOr(name: String, result: Result[Array[UInt8], IoError]) -> Array[UInt8] {
    match result {
        .Ok(bytes) => bytes,
        .Err(e) => {
            print("FAIL \(name)\n  error \(e)\n");
            Array[UInt8]()
        }
    }
}

/// The error kind's description, or "ok".
public func kindOf(result: Result[Array[UInt8], IoError]) -> String {
    match result {
        .Ok(_) => "ok",
        .Err(e) => e.kind.description()
    }
}
