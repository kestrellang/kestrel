module brotli_tests_tool

import brotli.(Brotli, BrotliDecoder)

// Decodes a .br file into <out>. With a step, reads it through
// TransformReader in reads of `step` bytes (default 4096).
// Exit code 1 and the error on stderr when decoding fails.

@main
func main() -> Int64 {
    let args = Process.arguments();
    if args.count < 3 {
        eprintln("usage: brtool <file.br> <out> [step]");
        return 2
    }
    guard let .Ok(data) = File.readBytes(Path(args(1))) else {
        eprintln("cannot read \(args(1))");
        return 2
    };
    var output = Array[UInt8]();
    if args.count >= 4 {
        let step = Int64(parsing: args(3)) ?? 4096;
        var reader = Cursor(bytes: data).transformed(by: BrotliDecoder());
        var chunk = Array[UInt8](repeating: 0, count: step);
        loop {
            match reader.read(into: chunk.asMutableSlice()) {
                .Ok(0) => break,
                .Ok(n) => output.append(contentsOf: chunk(0..<n)),
                .Err(error) => {
                    eprintln("\(error)");
                    return 1
                }
            }
        }
    } else {
        match Brotli.decompress(data) {
            .Ok(bytes) => output = bytes,
            .Err(error) => {
                eprintln("\(error)");
                return 1
            }
        }
    }
    match File.writeBytes(Path(args(2)), output) {
        .Ok(_) => 0,
        .Err(error) => {
            eprintln("\(error)");
            2
        }
    }
}
