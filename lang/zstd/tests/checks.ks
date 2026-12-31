module zstd_tests_checks

import zstd.(Zstd, ZstdDecoder, ZstdEncoder, ZstdError, ZstdDecoding)
import http.encoding.(ContentDecoders)
import std.streams.(Buffer)

// Round trips through libzstd at several levels and read/write sizes,
// frame boundaries, truncated and corrupt input, and the zstd
// Content-Encoding. Prints PASS/FAIL per check.

/// A reader that hands out at most `step` bytes per read.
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

func check(name: String, ok: Bool) {
    if ok { println("PASS \(name)"); } else { println("FAIL \(name)"); }
}

func corpus(count: Int64) -> Array[UInt8] {
    let words = ["alpha ", "beta ", "gamma ", "<td>", "</td>\n", "0123456789", "delta "];
    var out = Array[UInt8]();
    var state: Int64 = 99;
    while out.count < count {
        state = (state * 1103515245 + 12345) & 2147483647;
        out.append(contentsOf: words((state >> 16) % 7).bytes);
        if (state >> 8) % 5 == 0 { out.append(UInt8(truncating: state)); }
    }
    out
}

func readThrough(packed: Array[UInt8], step: Int64) -> Result[Array[UInt8], IoError] {
    var reader = Trickle(packed, step).transformed(by: ZstdDecoder());
    var out = Array[UInt8]();
    try reader.readAll(into: out);
    .Ok(out)
}

func writeThrough(data: &Array[UInt8], level: Int64, step: Int64) -> Result[Array[UInt8], IoError] {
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

func same[E](result: Result[Array[UInt8], E], expected: &Array[UInt8]) -> Bool {
    match result {
        .Ok(bytes) => bytes == expected,
        .Err(_) => false
    }
}

func kindOf(result: Result[Array[UInt8], IoError]) -> String {
    match result {
        .Ok(_) => "ok",
        .Err(e) => e.kind.description()
    }
}

func packed(data: &Array[UInt8], level: Int64) -> Array[UInt8] {
    match Zstd.compress(data, level: level) {
        .Ok(bytes) => bytes,
        .Err(_) => []
    }
}

@main
func main() {
    let text = corpus(120000);
    for level in [-5, 1, 3, 19] {
        let frame = packed(text, level);
        check("level \(level) compresses", frame.count > 0 and frame.count < text.count);
        check("level \(level) round trip", same(Zstd.decompress(frame), text));
        for step in [1, 7, 4096] {
            check("level \(level) reads of \(step)", same(readThrough(frame.clone(), step), text));
        }
        for step in [1, 4096, 100000] {
            match writeThrough(text, level, step) {
                .Ok(streamed) => check("level \(level) writes of \(step)", same(Zstd.decompress(streamed), text)),
                .Err(_) => check("level \(level) writes of \(step)", false)
            }
        }
    }

    let empty = Array[UInt8]();
    let emptyFrame = packed(empty, 3);
    check("empty input makes a frame", emptyFrame.count > 0);
    check("empty frame decodes", same(Zstd.decompress(emptyFrame), empty));

    let frame = packed(text, 3);
    var decoder = ZstdDecoder();
    let _ = decoder.transformAll(frame);
    check("isFinished after a frame", decoder.isFinished);
    var encoder = ZstdEncoder();
    let _ = encoder.transformAll(text);
    check("encoder not finished before finish", not encoder.isFinished);
    let _ = encoder.finishAll();
    check("encoder finished after finish", encoder.isFinished);

    var two = frame.clone();
    two.append(contentsOf: packed(text, 1));
    var both = text.clone();
    both.append(contentsOf: text);
    check("concatenated frames", same(Zstd.decompress(two), both));
    check("concatenated frames streamed", same(readThrough(two.clone(), 333), both));

    for cut in [0, 4, frame.count / 2, frame.count - 1] {
        var short = Array[UInt8]();
        short.append(contentsOf: frame(0..<cut));
        let oneShot = match Zstd.decompress(short) { .Ok(_) => false, .Err(e) => e == ZstdError.UnexpectedEnd };
        check("cut at \(cut) one-shot", oneShot);
        check("cut at \(cut) streamed", kindOf(readThrough(short.clone(), 4096)) == "unexpected end of stream");
    }
    var corrupt = frame.clone();
    corrupt(frame.count / 2) = corrupt(frame.count / 2) ^ 0x55;
    let corruptOneShot = match Zstd.decompress(corrupt) { .Ok(_) => false, .Err(.Library(_)) => true, .Err(_) => false };
    check("corrupt frame fails", corruptOneShot);
    check("corrupt frame streamed is invalid data", kindOf(readThrough(corrupt.clone(), 4096)) == "invalid data");
    var trailing = frame.clone();
    let garbage: Array[UInt8] = [1, 2, 3, 4, 5, 6, 7, 8];
    trailing.append(contentsOf: garbage);
    check("trailing garbage fails", match Zstd.decompress(trailing) { .Ok(_) => false, .Err(_) => true });
    match Zstd.decompress(corrupt) {
        .Ok(_) => check("error message", false),
        .Err(e) => check("error message (\(e))", "\(e)".starts(with: "zstd: "))
    }

    let decoders = ContentDecoders.standard().adding(ZstdDecoding());
    check("accept-encoding lists zstd", decoders.acceptEncoding() == "gzip, deflate, br, zstd");
    check("content-encoding zstd", same(decoders.decode(frame, contentEncoding: "zstd", limit: 1 << 24), text));
    check("content-encoding zstd limit", kindOf(decoders.decode(frame, contentEncoding: "zstd", limit: text.count - 1)) == "out of memory");
}
