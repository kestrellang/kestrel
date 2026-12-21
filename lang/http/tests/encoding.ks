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

/// `plain` below, compressed by the reference Brotli encoder at quality 11.
let brotliPlain: String = "1b9131001c8971acc82ac6c4a7d219e9002f6f5bc3358898d9db560029634305dd00e406173349138b3c7cf3c043b6fe8c22696ef5d7fb3e7f376b6f27f0e0d8b173d7ee3d7bf7d977bf13147600802030040a03bb5fe00300416008140676bfa0070082c010280cec7ec10f000481215018d8fd421e00080243a030b0fb853e00100486406160f70bf300401018028581dd2fec0300416008140676bf700f000481215018d84f4bf7e421108ac412a98c2c5cc11308456289544616aef0098422b1442a230b57f404429158229591852b7e02a1482c91cac8c2953c81502496486564e14a9f4028124ba432b270659e4028124ba432b270659f4028124ba432b270e59e4028124ba432b2fb5de17b02a1482c91cac8c2153c81502496486564e10a9f4028124ba432b270454f20148925521959b8e227108ac412a98c2c5cc91308456289544616aef4098422b1442a230b57e6098422b1442a230b57f6098422b1442a230b57ee098422b1442a23bbdf15bd27108ac412a98c2c5cc11308456289544616aef0098422b1442a230b57f404429158229591852b7e02a1482c91cac8c2953c81502496486564e14a9f4028124ba432b270659e4028124ba432b270659f4028124ba432b270e59e4028124ba432b2d301"

func fromHex(text: &String) -> Array[UInt8] {
    var out = Array[UInt8]();
    let digits = text.bytes;
    var i: Int64 = 0;
    while i + 1 < digits.count {
        let high = Int64(from: digits(i));
        let low = Int64(from: digits(i + 1));
        let h = if high >= 97 { high - 87 } else { high - 48 };
        let l = if low >= 97 { low - 87 } else { low - 48 };
        out.append(UInt8(truncating: h * 16 + l));
        i = i + 2;
    }
    out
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

    check("accept-encoding header", decoders.acceptEncoding() == "gzip, deflate, br");
    check("none is empty", ContentDecoders.none().isEmpty);

    check("gzip", decodes(decoders.decode(Gzip.compress(plain), contentEncoding: "gzip", limit: limit), plain));
    check("x-gzip alias", decodes(decoders.decode(Gzip.compress(plain), contentEncoding: "x-gzip", limit: limit), plain));
    check("token case", decodes(decoders.decode(Gzip.compress(plain), contentEncoding: "GZip", limit: limit), plain));
    check("deflate (zlib)", decodes(decoders.decode(Zlib.compress(plain), contentEncoding: "deflate", limit: limit), plain));
    check("deflate (raw)", decodes(decoders.decode(Deflate.compress(plain), contentEncoding: "deflate", limit: limit), plain));
    let brotli = fromHex(brotliPlain);
    check("br", decodes(decoders.decode(brotli, contentEncoding: "br", limit: limit), plain));
    check("br then gzip", decodes(decoders.decode(Gzip.compress(brotli), contentEncoding: "br, gzip", limit: limit), plain));
    var shortBrotli = Array[UInt8]();
    shortBrotli.append(contentsOf: brotli(0..<(brotli.count / 2)));
    check("truncated br", kindOf(decoders.decode(shortBrotli, contentEncoding: "br", limit: limit)) == "unexpected end of stream");
    check("br limit exceeded", kindOf(decoders.decode(brotli, contentEncoding: "br", limit: plain.count - 1)) == "out of memory");
    check("identity", decodes(decoders.decode(plain, contentEncoding: "identity", limit: limit), plain));

    // "deflate, gzip": deflate applied first, so gzip comes off first.
    let layered = Gzip.compress(Zlib.compress(plain));
    check("stacked codings", decodes(decoders.decode(layered, contentEncoding: "deflate, gzip", limit: limit), plain));

    check("unsupported token", kindOf(decoders.decode(plain, contentEncoding: "compress", limit: limit)) == "unsupported");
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
    match decoders.decode(plain, contentEncoding: "compress", limit: limit) {
        .Ok(_) => check("unsupported message", false),
        .Err(e) => check("unsupported message", "\(e)" == "unsupported: unsupported content encoding \"compress\"")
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
