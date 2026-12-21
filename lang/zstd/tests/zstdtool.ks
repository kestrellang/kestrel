module zstd_tests_tool

import zstd.(Zstd, ZstdDecoder, ZstdEncoder)
import zstd.(ZstdDecoding)
import std.streams.(Buffer)
import http.encoding.(ContentDecoders)

// zstdtool d <in> <out> [step]: decompresses <in>; with a step, through a
//   TransformReader in reads of that many bytes.
// zstdtool c <in> <out> <level> [step]: compresses; with a step, through a
//   TransformWriter in writes of that many bytes.
// zstdtool h <in> <out>: decodes <in> as a `Content-Encoding: zstd` body.
// Exit code 1 and the error on stderr when it fails.

func run(args: &Array[String]) -> Result[Array[UInt8], IoError] {
    let data = try File.readBytes(Path(args(2)));
    let streamed = args.count > (if args(1) == "c" { 5 } else { 4 });
    if args(1) == "h" {
        return ContentDecoders.none().adding(ZstdDecoding()).decode(data, contentEncoding: "zstd", limit: 1 << 30)
    }
    if args(1) == "d" {
        if not streamed {
            return Zstd.decompress(data).mapErr { IoError(kind: .InvalidData).caused(by: it) }
        }
        let step = Int64(parsing: args(4)) ?? 4096;
        var reader = Cursor(bytes: data).transformed(by: ZstdDecoder());
        var output = Array[UInt8]();
        var chunk = Array[UInt8](repeating: 0, count: step);
        loop {
            let n = try reader.read(into: chunk.asMutableSlice());
            if n == 0 { break }
            output.append(contentsOf: chunk(0..<n));
        }
        return .Ok(output)
    }
    let level = Int64(parsing: args(4)) ?? 3;
    if not streamed {
        return Zstd.compress(data, level: level).mapErr { IoError(kind: .InvalidData).caused(by: it) }
    }
    let step = Int64(parsing: args(5)) ?? 4096;
    var writer = Buffer().transformed(by: ZstdEncoder(level: level));
    var start: Int64 = 0;
    while start < data.count {
        var end = start + step;
        if end > data.count { end = data.count; }
        try writer.writeAll(from: data(start..<end));
        start = end;
    }
    let buffer = try writer.finish();
    .Ok(buffer.toArray())
}

@main
func main() -> Int64 {
    let args = Process.arguments();
    if args.count < 4 {
        eprintln("usage: zstdtool d|c <in> <out> [level] [step]");
        return 2
    }
    match run(args) {
        .Ok(output) => {
            if let .Err(error) = File.writeBytes(Path(args(3)), output) {
                eprintln("\(error)");
                return 2
            }
            0
        },
        .Err(error) => {
            eprintln("\(error)");
            1
        }
    }
}
