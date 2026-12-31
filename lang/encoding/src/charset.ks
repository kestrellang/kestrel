module encoding

// Charsets: the encodings of the WHATWG Encoding Standard, found by label,
// sniffed from a byte order mark, and decoded to UTF-8. Names and labels
// are generated into labels.ks.

/// A character encoding from the WHATWG Encoding Standard: the set
/// browsers support, under the names and labels they accept.
///
/// # Examples
///
/// ```
/// let charset = Charset(label: " Latin1 ") ?? .UTF8;   // .Windows1252
/// println(charset.name);                               // "windows-1252"
/// let text = charset.decode(body);                     // String
/// ```
@derive(Equatable, Hashable)
public enum Charset {
    case UTF8
    case IBM866
    case ISO8859_2
    case ISO8859_3
    case ISO8859_4
    case ISO8859_5
    case ISO8859_6
    case ISO8859_7
    case ISO8859_8
    /// ISO-8859-8 in logical order. Decodes the same as `ISO8859_8`.
    case ISO8859_8I
    case ISO8859_10
    case ISO8859_13
    case ISO8859_14
    case ISO8859_15
    case ISO8859_16
    case KOI8R
    case KOI8U
    case Macintosh
    case Windows874
    case Windows1250
    case Windows1251
    /// Also what the labels `latin1`, `iso-8859-1` and `ascii` mean on
    /// the web.
    case Windows1252
    case Windows1253
    case Windows1254
    case Windows1255
    case Windows1256
    case Windows1257
    case Windows1258
    case XMacCyrillic
    /// Decodes the same as `GB18030`.
    case GBK
    case GB18030
    case Big5
    case EUCJP
    case ISO2022JP
    case ShiftJIS
    case EUCKR
    /// Labels for encodings that are unsafe to decode, such as
    /// ISO-2022-KR. Any input decodes to a single U+FFFD.
    case Replacement
    case UTF16BE
    case UTF16LE
    /// Bytes 0x80 to 0xFF map to U+F780 to U+F7FF.
    case XUserDefined
}

extend Charset {
    /// @name From Label
    /// The charset a label names, as in `<meta charset>` or a
    /// `Content-Type` header. Ignores ASCII case and surrounding ASCII
    /// whitespace. Null for an unknown label.
    public init(label label: &StringSlice)? {
        var bytes: [UInt8] = [];
        for byte in label.bytes {
            bytes.append(if byte >= 0x41 and byte <= 0x5A { byte.addWrapping(0x20) } else { byte });
        }
        var start: Int64 = 0;
        var end = bytes.count;
        while start < end and isAsciiWhitespace(bytes(start)) { start += 1; }
        while end > start and isAsciiWhitespace(bytes(end - 1)) { end -= 1; }
        guard let some charset = charsetForLowercaseLabel(String(fromUtf8Unchecked: bytes(start..<end))) else {
            return null;
        }
        self = charset;
    }

    /// The charset a byte order mark at the start of `bytes` names, and the
    /// mark's length. Recognizes the UTF-8, UTF-16BE and UTF-16LE marks.
    public static func sniff(bytes: &Slice[UInt8]) -> (Charset, Int64)? {
        if bytes.count >= 3 and bytes(0) == 0xEF and bytes(1) == 0xBB and bytes(2) == 0xBF {
            return (Charset.UTF8, 3);
        }
        if bytes.count >= 2 and bytes(0) == 0xFE and bytes(1) == 0xFF {
            return (Charset.UTF16BE, 2);
        }
        if bytes.count >= 2 and bytes(0) == 0xFF and bytes(1) == 0xFE {
            return (Charset.UTF16LE, 2);
        }
        null
    }

    /// Decodes `bytes` to a string, as browsers decode a page: a byte order
    /// mark overrides this charset, and malformed input becomes U+FFFD.
    public func decode(bytes: &Slice[UInt8]) -> String {
        var decoder = TextDecoder(self);
        String(fromUtf8Unchecked: runAll(decoder, bytes))
    }

    /// Decodes `bytes` to a string, failing on the first malformed
    /// sequence. A byte order mark overrides this charset.
    ///
    /// # Errors
    ///
    /// `Malformed` with the offset of the bad input.
    public func decode(strict bytes: &Slice[UInt8]) -> Result[String, EncodingError] {
        var decoder = TextDecoder(self, fatal: true);
        .Ok(String(fromUtf8Unchecked: try tryRunAll(decoder, bytes)))
    }
}
