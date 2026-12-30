# Encoding

Base64, base32, hex, percent-encoding, and decoding every charset in the [WHATWG Encoding Standard](https://encoding.spec.whatwg.org/) to UTF-8, in pure Kestrel. Every codec is a `std.streams.Transform`, so it stacks on any reader or writer.

## Installation

```toml
[dependencies]
encoding = { path = "../../lang/encoding" }
```

## Usage

One-shot helpers:

```kestrel
import encoding.(Base64, Hex, Percent, PercentEncodeSet, Charset)

let text = Base64.encode(bytes);                              // "aGVsbG8="
let token = Base64.encode(key, alphabet: .URLSafe, padded: false);
let back = try Base64.decode(text);                           // Result[Array[UInt8], EncodingError]

let secret = Base32.encode(key, padded: false);               // "NBUSC"

let digest = Hex.encode(hash);                                // "cafe…"
let raw = try Hex.decode("CAFE");

let query = Percent.encode("a b&c", set: .component);         // "a%20b%26c"
let form = Percent.encode("a b&c", set: .form);               // "a+b%26c"
let path = Percent.decodeText("caf%C3%A9");                   // "café"

let charset = Charset(label: "Shift_JIS") ?? .UTF8;
let page = charset.decode(body);                              // String, U+FFFD for bad bytes
let checked = try charset.decode(strict: body);               // fails on bad bytes
```

Streaming, through `transformed(by:)`:

```kestrel
import encoding.(Base64Decoder, TextDecoder, Charset)

// A windows-1252 page, decoded to UTF-8 as it arrives.
var reader = socket.buffered().transformed(by: TextDecoder(.Windows1252));
let html = try reader.readText();

// Base64 of gzip: transforms stack.
var body = request.body.transformed(by: Base64Decoder()).transformed(by: GzipDecoder());
```

## API

### Binary to text

| Type | What it does |
|---|---|
| `Base64`, `Base64Encoder`, `Base64Decoder` | RFC 4648 base64, `.Standard` or `.URLSafe` alphabet, padded or not. Decoding skips ASCII whitespace and accepts missing padding. |
| `Base32`, `Base32Encoder`, `Base32Decoder` | RFC 4648 base32, padded or not. Decoding takes either case, skips whitespace and hyphens, and accepts missing padding. |
| `Hex`, `HexEncoder`, `HexDecoder` | Two digits per byte; lowercase by default, decodes either case. |
| `Percent`, `PercentEncoder`, `PercentDecoder` | Percent-encoding with the WHATWG URL sets: `controls`, `fragment`, `query`, `specialQuery`, `path`, `userinfo`, `component`, `form`. Decoding never fails. |

### Charsets

`Charset` has a case for each of the 40 WHATWG encodings: UTF-8, UTF-16LE/BE, the 28 single-byte charsets (windows-125x, ISO-8859-x, KOI8, IBM866, macintosh, x-mac-cyrillic, windows-874), GBK, gb18030, Big5, EUC-JP, ISO-2022-JP, Shift_JIS, EUC-KR, replacement and x-user-defined.

- `Charset(label:)` finds one by any of its 228 WHATWG labels, so `"latin1"` and `"ascii"` give `.Windows1252`, as they do in browsers.
- `Charset.sniff(_:)` reads a byte order mark.
- `TextDecoder(charset, fatal:, bom:)` is the streaming decoder. By default a byte order mark picks the charset (`.Sniff`, the HTML rule); `.Strip` removes only a mark for its own charset, and `.Keep` decodes it as U+FEFF.

Malformed input decodes to U+FFFD exactly as the Encoding Standard's algorithms say, so a page decodes the same here as in a browser.

Encoding UTF-8 into legacy charsets isn't included yet.

### Errors

`EncodingError` conforms to `Error`: `InvalidByte(byte:offset:)`, `UnexpectedEnd`, and `Malformed(offset:)` (fatal decoding only). Through a stream adapter it becomes the `cause()` of an `IoError`.

## Tables

`src/data/*.bin` and `src/labels.ks` are generated from the WHATWG index files by `tools/generate_tables.py`. Rerun it when the standard changes; don't edit them by hand.

## Tests

```sh
lang/encoding/tests/run.sh
```

Runs the known-answer and stream checks. With cargo and python3 available, it also decodes random input in every charset with this package and with [encoding_rs](https://crates.io/crates/encoding_rs), and fails on any difference.
