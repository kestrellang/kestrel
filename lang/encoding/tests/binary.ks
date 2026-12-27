// Base64, base32, hex and percent-encoding: RFC 4648 and WHATWG URL known answers,
// error cases, and round trips through the stream adapters.

module encoding_tests_binary

import encoding_tests_support.(check, checkText, readThrough, writeThrough, bytesOr, kindOf)
import encoding.(Base64, Base64Alphabet, Base64Encoder, Base64Decoder, Base32, Base32Encoder, Base32Decoder, Hex, HexEncoder, HexDecoder,
    Percent, PercentEncodeSet, PercentEncoder, PercentDecoder, EncodingError)

func decoded(result: Result[Array[UInt8], EncodingError]) -> String {
    match result {
        .Ok(bytes) => String(fromUtf8Lossy: bytes),
        .Err(e) => e.description()
    }
}

/// Every byte value, three times over, so every 3-byte alignment is covered.
func allBytes() -> Array[UInt8] {
    var bytes = Array[UInt8]();
    for _ in 0..<3 {
        for b in 0..<256 { bytes.append(UInt8(truncating: b)); }
    }
    bytes.append(7);
    bytes
}

func base64() {
    // RFC 4648 §10.
    let vectors = [("", "", ""), ("f", "Zg==", "Zg"), ("fo", "Zm8=", "Zm8"), ("foo", "Zm9v", "Zm9v"),
        ("foob", "Zm9vYg==", "Zm9vYg"), ("fooba", "Zm9vYmE=", "Zm9vYmE"), ("foobar", "Zm9vYmFy", "Zm9vYmFy")];
    for (plain, padded, unpadded) in vectors {
        checkText("base64 encode \"\(plain)\"", Base64.encode(plain.toBytes()), padded);
        checkText("base64 encode unpadded \"\(plain)\"", Base64.encode(plain.toBytes(), padded: false), unpadded);
        checkText("base64 decode \(padded)", decoded(Base64.decode(padded)), plain);
        checkText("base64 decode \(unpadded)", decoded(Base64.decode(unpadded)), plain);
    }

    // The URL-safe alphabet swaps + and / for - and _.
    let marks: [UInt8] = [0xFB, 0xFF, 0xBF];
    checkText("base64 standard 62/63", Base64.encode(marks), "+/+/");
    checkText("base64 url-safe 62/63", Base64.encode(marks, alphabet: .URLSafe), "-_-_");
    check("base64 url-safe decode", Base64.decode("-_-_", alphabet: .URLSafe) == .Ok(marks));
    check("base64 standard rejects -", Base64.decode("-_-_") == .Err(.InvalidByte(byte: 0x2D, offset: 0)));
    check("base64 url-safe rejects +", Base64.decode("+/+/", alphabet: .URLSafe) == .Err(.InvalidByte(byte: 0x2B, offset: 0)));

    // Whitespace is skipped, as in PEM and data URLs.
    checkText("base64 whitespace", decoded(Base64.decode(" Zm9v\r\nYmFy\t")), "foobar");

    // Errors.
    check("base64 bad character", Base64.decode("Zm9v!") == .Err(.InvalidByte(byte: 0x21, offset: 4)));
    check("base64 one leftover character", Base64.decode("Zm9vY") == .Err(.UnexpectedEnd));
    check("base64 too much padding", Base64.decode("Zg===") == .Err(.InvalidByte(byte: 0x3D, offset: 4)));
    check("base64 padding too early", Base64.decode("Z===") == .Err(.InvalidByte(byte: 0x3D, offset: 1)));
    check("base64 text after padding", Base64.decode("Zg==Zg==") == .Err(.InvalidByte(byte: 0x5A, offset: 4)));
    check("base64 short padding", Base64.decode("Zg=") == .Err(.UnexpectedEnd));
    match Base64.decode("Zm9v!") {
        .Ok(_) => check("base64 error message", false),
        .Err(e) => checkText("base64 error message", "\(e)", "encoding: invalid byte 0x21 at 4")
    };
}

func base32() {
    // RFC 4648 §10.
    let vectors = [("", "", ""), ("f", "MY======", "MY"), ("fo", "MZXQ====", "MZXQ"), ("foo", "MZXW6===", "MZXW6"),
        ("foob", "MZXW6YQ=", "MZXW6YQ"), ("fooba", "MZXW6YTB", "MZXW6YTB"), ("foobar", "MZXW6YTBOI======", "MZXW6YTBOI")];
    for (plain, padded, unpadded) in vectors {
        checkText("base32 encode \"\(plain)\"", Base32.encode(plain.toBytes()), padded);
        checkText("base32 encode unpadded \"\(plain)\"", Base32.encode(plain.toBytes(), padded: false), unpadded);
        checkText("base32 decode \(padded)", decoded(Base32.decode(padded)), plain);
        checkText("base32 decode \(unpadded)", decoded(Base32.decode(unpadded)), plain);
    }
    checkText("base32 as typed", decoded(Base32.decode(" mzxw-6ytb oi")), "foobar");

    check("base32 bad character", Base32.decode("MZX1") == .Err(.InvalidByte(byte: 0x31, offset: 3)));
    for text in ["M", "MZX", "MZXW6Y"] { check("base32 impossible length \(text)", Base32.decode(text) == .Err(.UnexpectedEnd)); }
    check("base32 leftover bits", Base32.decode("MZ") == .Err(.UnexpectedEnd));
    check("base32 short padding", Base32.decode("MY===") == .Err(.UnexpectedEnd));
    check("base32 too much padding", Base32.decode("MY=======") == .Err(.InvalidByte(byte: 0x3D, offset: 8)));
    check("base32 only padding", Base32.decode("=") == .Err(.InvalidByte(byte: 0x3D, offset: 0)));
    check("base32 padding too early", Base32.decode("MZX=====") == .Err(.InvalidByte(byte: 0x3D, offset: 3)));
    check("base32 text after padding", Base32.decode("MY======MY") == .Err(.InvalidByte(byte: 0x4D, offset: 8)));
}

func hex() {
    let cafe: [UInt8] = [0xCA, 0xFE, 0x00, 0x09];
    checkText("hex encode", Hex.encode(cafe), "cafe0009");
    checkText("hex encode uppercase", Hex.encode(cafe, uppercase: true), "CAFE0009");
    check("hex decode mixed case", Hex.decode("CafE0009") == .Ok(cafe));
    check("hex decode empty", Hex.decode("") == .Ok(Array[UInt8]()));
    check("hex odd length", Hex.decode("caf") == .Err(.UnexpectedEnd));
    check("hex bad digit", Hex.decode("cafg") == .Err(.InvalidByte(byte: 0x67, offset: 3)));
}

func percent() {
    // Each WHATWG set, on the same text.
    let text = "a b\"#<>?`{}/:;=@[\\]|$%&+,!'()~*é";
    checkText("percent controls", Percent.encode(text, set: .controls), "a b\"#<>?`{}/:;=@[\\]|$%&+,!'()~*%C3%A9");
    checkText("percent fragment", Percent.encode(text, set: .fragment), "a%20b%22#%3C%3E?%60{}/:;=@[\\]|$%&+,!'()~*%C3%A9");
    checkText("percent query", Percent.encode(text, set: .query), "a%20b%22%23%3C%3E?`{}/:;=@[\\]|$%&+,!'()~*%C3%A9");
    checkText("percent special query", Percent.encode(text, set: .specialQuery), "a%20b%22%23%3C%3E?`{}/:;=@[\\]|$%&+,!%27()~*%C3%A9");
    checkText("percent path", Percent.encode(text, set: .path), "a%20b%22%23%3C%3E%3F%60%7B%7D/:;=@[\\]|$%&+,!'()~*%C3%A9");
    checkText("percent userinfo", Percent.encode(text, set: .userinfo), "a%20b%22%23%3C%3E%3F%60%7B%7D%2F%3A%3B%3D%40%5B%5C%5D%7C$%&+,!'()~*%C3%A9");
    checkText("percent component", Percent.encode(text, set: .component), "a%20b%22%23%3C%3E%3F%60%7B%7D%2F%3A%3B%3D%40%5B%5C%5D%7C%24%25%26%2B%2C!'()~*%C3%A9");
    checkText("percent form", Percent.encode(text, set: .form), "a+b%22%23%3C%3E%3F%60%7B%7D%2F%3A%3B%3D%40%5B%5C%5D%7C%24%25%26%2B%2C%21%27%28%29%7E*%C3%A9");
    checkText("percent control bytes", Percent.encode("\u{0}\u{1F}\u{7F}", set: .controls), "%00%1F%7F");
    checkText("percent adding", Percent.encode("a*b", set: PercentEncodeSet.path.adding("*")), "a%2Ab");
    check("percent contains", PercentEncodeSet.path.contains(0x3F) and not PercentEncodeSet.query.contains(0x3F));

    // Decoding never fails; broken escapes pass through.
    checkText("percent decode", Percent.decodeText("%E2%82%ac%20x"), "€ x");
    checkText("percent decode broken escapes", Percent.decodeText("%4%41%zz%"), "%4A%zz%");
    checkText("percent decode trailing digit", Percent.decodeText("100%4"), "100%4");
    checkText("percent decode keeps plus", Percent.decodeText("a+b"), "a+b");
    checkText("percent decode plus as space", Percent.decodeText("a+b%2B", plusAsSpace: true), "a b+");
    checkText("percent decode invalid utf-8", Percent.decodeText("%FF"), "\u{FFFD}");
}

func streams() {
    let data = allBytes();
    let packed = Base64.encode(data).toBytes();
    let packedUrl = Base64.encode(data, alphabet: .URLSafe, padded: false).toBytes();
    let letters = Base32.encode(data).toBytes();
    let digits = Hex.encode(data).toBytes();
    let escaped = Percent.encode(bytes: data, set: .component).toBytes();
    for step in [1, 7, 4096] {
        for chunk in [1, 3, 4096] {
            let label = "step \(step) chunk \(chunk)";
            check("base64 read \(label)", bytesOr("base64 read", readThrough(Base64Decoder(), packed, step, chunk)) == data);
            check("base64 url read \(label)", bytesOr("base64 url read", readThrough(Base64Decoder(alphabet: .URLSafe), packedUrl, step, chunk)) == data);
            check("base64 encode read \(label)", bytesOr("base64 encode read", readThrough(Base64Encoder(), data, step, chunk)) == packed);
            check("base32 read \(label)", bytesOr("base32 read", readThrough(Base32Decoder(), letters, step, chunk)) == data);
            check("base32 encode read \(label)", bytesOr("base32 encode read", readThrough(Base32Encoder(), data, step, chunk)) == letters);
            check("hex read \(label)", bytesOr("hex read", readThrough(HexDecoder(), digits, step, chunk)) == data);
            check("hex encode read \(label)", bytesOr("hex encode read", readThrough(HexEncoder(), data, step, chunk)) == digits);
            check("percent read \(label)", bytesOr("percent read", readThrough(PercentDecoder(), escaped, step, chunk)) == data);
            check("percent encode read \(label)", bytesOr("percent encode read", readThrough(PercentEncoder(set: .component), data, step, chunk)) == escaped);
        }
        check("base64 write step \(step)", bytesOr("base64 write", writeThrough(Base64Encoder(), data, step)) == packed);
        check("base64 decode write step \(step)", bytesOr("base64 decode write", writeThrough(Base64Decoder(), packed, step)) == data);
        check("hex write step \(step)", bytesOr("hex write", writeThrough(HexEncoder(), data, step)) == digits);
        check("percent write step \(step)", bytesOr("percent write", writeThrough(PercentEncoder(set: .component), data, step)) == escaped);
    }

    // Truncated input surfaces as UnexpectedEnd, bad input as InvalidData
    // with the EncodingError as its cause.
    check("base64 truncated read", kindOf(readThrough(Base64Decoder(), "Zm9vY".toBytes(), 7, 64)) == "unexpected end of stream");
    check("hex truncated read", kindOf(readThrough(HexDecoder(), "abc".toBytes(), 1, 64)) == "unexpected end of stream");
    match readThrough(HexDecoder(), "abxz".toBytes(), 7, 64) {
        .Ok(_) => check("hex corrupt read fails", false),
        .Err(e) => {
            check("hex corrupt read is invalid data", e.kind == .InvalidData);
            checkText("hex corrupt read message", "\(e)", "invalid data: encoding: invalid byte 0x78 at 2");
        }
    }
}

@main
func main() {
    base64();
    base32();
    hex();
    percent();
    streams();
}
