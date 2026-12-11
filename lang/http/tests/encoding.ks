// http.encoding checks: Content-Encoding decoding through the registry,
// size limits, and Accept-Encoding negotiation. Prints one PASS/FAIL line
// per check.

module http.tests

import http.encoding.(ContentDecoders, ContentDecoding, ContentEncoding, GzipDecoding)
import deflate.(Gzip, Zlib, Deflate)
import std.streams.(IoError, IoErrorKind)

func check(name: String, ok: Bool) {
    if ok { println("PASS \(name)"); } else { println("FAIL \(name)"); }
}

func bytes(text: String) -> Array[UInt8] {
    var out = Array[UInt8]();
    out.append(contentsOf: text.bytes);
    out
}

func decodes(result: Result[Array[UInt8], IoError], expected: Array[UInt8]) -> Bool {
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
    let decoders = ContentDecoders.standard();
    var text = String();
    for i in 0..<400 { text.append("line \(i) of a compressible body\n"); }
    let plain = bytes(text);
    let limit: Int64 = 1 << 24;

    check("accept-encoding header", decoders.acceptEncoding() == "gzip, deflate");
    check("none is empty", ContentDecoders.none().isEmpty);

    check("gzip", decodes(decoders.decode(Gzip.compress(plain), contentEncoding: "gzip", limit: limit), plain));
    check("x-gzip alias", decodes(decoders.decode(Gzip.compress(plain), contentEncoding: "x-gzip", limit: limit), plain));
    check("token case", decodes(decoders.decode(Gzip.compress(plain), contentEncoding: "GZip", limit: limit), plain));
    check("deflate (zlib)", decodes(decoders.decode(Zlib.compress(plain), contentEncoding: "deflate", limit: limit), plain));
    check("deflate (raw)", decodes(decoders.decode(Deflate.compress(plain), contentEncoding: "deflate", limit: limit), plain));
    check("identity", decodes(decoders.decode(plain, contentEncoding: "identity", limit: limit), plain));

    // "deflate, gzip": deflate applied first, so gzip comes off first.
    let layered = Gzip.compress(Zlib.compress(plain));
    check("stacked codings", decodes(decoders.decode(layered, contentEncoding: "deflate, gzip", limit: limit), plain));

    check("unsupported token", kindOf(decoders.decode(plain, contentEncoding: "br", limit: limit)) == "unsupported");
    check("none refuses gzip", kindOf(ContentDecoders.none().decode(Gzip.compress(plain), contentEncoding: "gzip", limit: limit)) == "unsupported");

    let packed = Gzip.compress(plain);
    var truncated = Array[UInt8]();
    truncated.append(contentsOf: packed(0..<(packed.count / 2)));
    check("truncated gzip", kindOf(decoders.decode(truncated, contentEncoding: "gzip", limit: limit)) == "unexpected end of stream");
    var corrupt = packed.clone();
    corrupt(20) = corrupt(20) ^ 0x55;
    check("corrupt gzip", kindOf(decoders.decode(corrupt, contentEncoding: "gzip", limit: limit)) == "invalid data");

    check("limit exact", decodes(decoders.decode(packed, contentEncoding: "gzip", limit: plain.count), plain));
    check("limit exceeded", kindOf(decoders.decode(packed, contentEncoding: "gzip", limit: plain.count - 1)) == "out of memory");
    match decoders.decode(plain, contentEncoding: "br", limit: limit) {
        .Ok(_) => check("unsupported message", false),
        .Err(e) => check("unsupported message", "\(e)" == "unsupported: unsupported content encoding \"br\"")
    }

    let both = [ContentEncoding.Gzip, ContentEncoding.Deflate];
    check("negotiate plain list", ContentEncoding.negotiate("gzip, deflate", offered: both) == .Some(.Gzip));
    check("negotiate q-values", ContentEncoding.negotiate("deflate, gzip;q=0.5", offered: both) == .Some(.Deflate));
    check("negotiate refused", ContentEncoding.negotiate("gzip;q=0", offered: [ContentEncoding.Gzip]) == .None);
    check("negotiate identity only", ContentEncoding.negotiate("identity", offered: both) == .None);
    check("negotiate wildcard", ContentEncoding.negotiate("*", offered: both) == .Some(.Gzip));
    check("negotiate wildcard minus gzip", ContentEncoding.negotiate("*, gzip;q=0", offered: both) == .Some(.Deflate));
    check("negotiate x-gzip", ContentEncoding.negotiate("x-gzip", offered: both) == .Some(.Gzip));
    check("negotiate empty", ContentEncoding.negotiate("", offered: both) == .None);

    match ContentEncoding.Gzip.encode(plain.asSlice()) {
        encoded => check("encode gzip round trip", decodes(decoders.decode(encoded, contentEncoding: "gzip", limit: limit), plain))
    }
}
