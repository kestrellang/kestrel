// Runs every format through std.streams: TransformReader over readers that
// hand out 1, 7 and 4096 bytes per read, TransformWriter fed in writes of
// the same sizes, and truncated or corrupt input surfacing as IoError.

module deflate_tests_fixtures

import std.streams.(Buffer, Cursor, IoErrorKind, Readable, Writable, Transform)
import deflate.(Inflater, Deflater, ZlibDecoder, ZlibEncoder, GzipDecoder, GzipEncoder, Deflate, Zlib, Gzip, CompressionLevel, DeflateError)

/// A reader that hands out at most `step` bytes per read, to exercise every
/// split of the compressed stream.
struct Trickle: Readable {
    var bytes: Array[UInt8];
    var position: Int64;
    let step: Int64;

    init(bytes: Array[UInt8], step: Int64) {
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

/// Decodes `packed` through a TransformReader reading `step` bytes at a time.
func readThrough[T](consuming decoder: T, packed: Array[UInt8], step: Int64) -> Result[Array[UInt8], IoError] where T: Transform, T: not Copyable {
    var reader = Trickle(packed, step).transformed(by: decoder);
    var out = Array[UInt8]();
    try reader.readAll(into: out);
    .Ok(out)
}

/// Encodes `data` through a TransformWriter, `step` bytes per write.
func writeThrough[T](consuming encoder: T, data: Array[UInt8], step: Int64) -> Result[Array[UInt8], IoError] where T: Transform, T: not Copyable {
    var writer = Buffer().transformed(by: encoder);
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

func same(result: Result[Array[UInt8], IoError], expected: Array[UInt8]) -> Bool {
    match result {
        .Ok(output) => output == expected,
        .Err(_) => false
    }
}

func decodes(result: Result[Array[UInt8], DeflateError], expected: Array[UInt8]) -> Bool {
    match result {
        .Ok(output) => output == expected,
        .Err(_) => false
    }
}

func kindOf(result: Result[Array[UInt8], IoError]) -> String {
    match result {
        .Ok(_) => "ok",
        .Err(e) => e.kind.description()
    }
}

@main
func main() {
    var large = text(150000);
    large.append(contentsOf: noise(40000));
    large.append(contentsOf: pattern(60000));

    var names = allInputNames();
    names.append("large");
    for name in names {
        var data = input(named: name);
        if name == "large" { data = large; }
        let raw = Deflate.compress(data);
        let zlib = Zlib.compress(data);
        let gzip = Gzip.compress(data);
        for step in [1, 7, 4096] {
            // A 1-byte trickle through the large input is slow and adds
            // nothing the small inputs don't cover.
            if step == 1 and name == "large" { continue; }
            check("read raw \(name) step \(step)", same(readThrough(Inflater(), raw, step), data));
            check("read zlib \(name) step \(step)", same(readThrough(ZlibDecoder(), zlib, step), data));
            check("read gzip \(name) step \(step)", same(readThrough(GzipDecoder(), gzip, step), data));

            match writeThrough(GzipEncoder(level: .best), data, step) {
                .Ok(packed) => {
                    check("write gzip \(name) step \(step)", decodes(Gzip.decompress(packed), data));
                    check("gzip round trip \(name) step \(step)", same(readThrough(GzipDecoder(), packed, step), data));
                },
                .Err(_) => check("write gzip \(name) step \(step)", false)
            }
            match writeThrough(ZlibEncoder(), data, step) {
                .Ok(packed) => check("write zlib \(name) step \(step)", decodes(Zlib.decompress(packed), data)),
                .Err(_) => check("write zlib \(name) step \(step)", false)
            }
            match writeThrough(Deflater(level: .fastest), data, step) {
                .Ok(packed) => check("write raw \(name) step \(step)", decodes(Deflate.decompress(packed), data)),
                .Err(_) => check("write raw \(name) step \(step)", false)
            }
        }
    }

    // Truncation: the inner stream ends before the gzip trailer.
    let packed = Gzip.compress(text(5000));
    for cut in [1, 10, packed.count / 2, packed.count - 1] {
        var truncated = Array[UInt8]();
        truncated.append(contentsOf: packed(0..<cut));
        let result = readThrough(GzipDecoder(), truncated, 4096);
        check("truncated gzip at \(cut) is unexpected end", kindOf(result) == "unexpected end of stream");
    }

    // Corruption: a bad CRC is invalid data, with the deflate error as cause.
    var corrupt = packed.clone();
    corrupt(corrupt.count - 6) = corrupt(corrupt.count - 6) ^ 0xFF;
    match readThrough(GzipDecoder(), corrupt, 4096) {
        .Ok(_) => check("corrupt gzip fails", false),
        .Err(e) => {
            check("corrupt gzip is invalid data", e.kind == .InvalidData);
            check("corrupt gzip keeps its cause", match e.cause() { .Some(_) => true, .None => false });
            check("corrupt gzip message", "\(e)" == "invalid data: deflate: checksum mismatch");
        }
    }

    // The one-shot helpers on Transform.
    var encoder = GzipEncoder();
    let data = text(3000);
    var oneShot = Array[UInt8]();
    match encoder.transformAll(data.asSlice()) { .Ok(bytes) => oneShot.append(contentsOf: bytes), .Err(_) => {} };
    match encoder.finishAll() { .Ok(bytes) => oneShot.append(contentsOf: bytes), .Err(_) => {} };
    check("transformAll and finishAll", decodes(Gzip.decompress(oneShot), data));
}
