/// Content-Encoding: decoding compressed bodies, and choosing an encoding
/// from a client's Accept-Encoding.
///
/// A `ContentDecoders` registry maps header tokens (`gzip`, `deflate`, `br`) to
/// decoders. swoop uses it to decode responses and to build its
/// Accept-Encoding header; perch uses it to decode request bodies. A codec
/// package plugs in by conforming a type to `ContentDecoding` and adding it
/// with `ContentDecoders.adding(_:)`.
///
/// # Examples
///
/// ```
/// let decoders = ContentDecoders.standard();
/// decoders.acceptEncoding();                    // "gzip, deflate, br"
/// let body = try decoders.decode(raw, contentEncoding: "gzip", limit: 1 << 26);
/// ```

module http.encoding

import std.streams.(Cursor, IoError, IoErrorKind, Readable, Transform)
import brotli.(BrotliDecoder)
import deflate.(GzipDecoder, ZlibDecoder, Inflater, Gzip as GzipFormat, Zlib as ZlibFormat, CompressionLevel)

// ============================================================================
// DECODING
// ============================================================================

/// Decodes one Content-Encoding.
///
/// # Examples
///
/// ```
/// struct ZstdDecoding: ContentDecoding {
///     public var token: String { "zstd" }
///     public func decode(body: &Slice[UInt8], limit limit: Int64) -> Result[Array[UInt8], IoError] {
///         decodeBody(body, with: ZstdDecoder(), limit: limit)
///     }
/// }
/// ```
public protocol ContentDecoding {
    /// The lowercase header token, such as `"gzip"`.
    var token: String { get }

    /// Decodes `body`. Fails with `InvalidData` when the body is corrupt,
    /// `UnexpectedEnd` when it's truncated, and `OutOfMemory` when the
    /// output would pass `limit` bytes.
    func decode(body: &Slice[UInt8], limit limit: Int64) -> Result[Array[UInt8], IoError]
}

/// Decodes all of `body` through `transform`, failing once the output passes
/// `limit` bytes. Codecs use it to implement `ContentDecoding.decode`.
public func decodeBody[T](body: &Slice[UInt8], consuming with transform: T, limit limit: Int64) -> Result[Array[UInt8], IoError]
    where T: Transform, T: not Copyable, T: not Static {
    var input = Array[UInt8]();
    input.append(contentsOf: body);
    // One byte past the limit tells "exactly at the limit" from "over it".
    var reader = Cursor(bytes: input).transformed(by: transform).take(bytes: limit + 1);
    var output = Array[UInt8]();
    try reader.readAll(into: output);
    if output.count > limit {
        return .Err(IoError(kind: .OutOfMemory).caused(by: ContentEncodingError.TooLarge(limit)))
    }
    .Ok(output)
}

/// `gzip` and its legacy alias `x-gzip`.
public struct GzipDecoding: ContentDecoding {
    public init() {}
    public var token: String { "gzip" }
    public func decode(body: &Slice[UInt8], limit limit: Int64) -> Result[Array[UInt8], IoError] {
        decodeBody(body, with: GzipDecoder(), limit: limit)
    }
}

/// `deflate`: zlib-wrapped DEFLATE (RFC 9110). Some servers send raw
/// DEFLATE under this token instead, so a body without a zlib header is
/// read as raw.
public struct DeflateDecoding: ContentDecoding {
    public init() {}
    public var token: String { "deflate" }
    public func decode(body: &Slice[UInt8], limit limit: Int64) -> Result[Array[UInt8], IoError] {
        if hasZlibHeader(body) {
            return decodeBody(body, with: ZlibDecoder(), limit: limit)
        }
        decodeBody(body, with: Inflater(), limit: limit)
    }
}

/// `br`: Brotli (RFC 7932).
public struct BrotliDecoding: ContentDecoding {
    public init() {}
    public var token: String { "br" }
    public func decode(body: &Slice[UInt8], limit limit: Int64) -> Result[Array[UInt8], IoError] {
        decodeBody(body, with: BrotliDecoder(), limit: limit)
    }
}

/// True when `body` starts with a valid zlib header (RFC 1950 section 2.2).
func hasZlibHeader(body: &Slice[UInt8]) -> Bool {
    if body.count < 2 { return false; }
    let cmf = Int64(from: body(0));
    let flags = Int64(from: body(1));
    (cmf & 0x0F) == 8 and ((cmf << 8) | flags) % 31 == 0
}

/// Why a Content-Encoding couldn't be decoded. The cause of the `IoError`
/// `ContentDecoders.decode` returns.
public enum ContentEncodingError: Error {
    /// No decoder is registered for the token.
    case Unsupported(String)
    /// The decoded body passed the limit, in bytes.
    case TooLarge(Int64)

    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        match self {
            .Unsupported(token) => writer.pad("unsupported content encoding \"\(token)\"", options),
            .TooLarge(limit) => writer.pad("decoded body larger than \(limit) bytes", options)
        }
    }
}

// ============================================================================
// REGISTRY
// ============================================================================

/// The Content-Encodings a client or server can decode, keyed by token.
///
/// `standard()` has gzip (also as `x-gzip`), deflate and br. `identity` is
/// always accepted and needs no decoder.
public struct ContentDecoders: Cloneable {
    var decoders: Array[any ContentDecoding]

    /// @name Standard
    /// gzip, deflate and br.
    public static func standard() -> ContentDecoders {
        ContentDecoders(decoders: [GzipDecoding(), DeflateDecoding(), BrotliDecoding()])
    }

    /// @name None
    /// No decoders: only `identity` bodies are accepted.
    public static func none() -> ContentDecoders {
        ContentDecoders(decoders: [])
    }

    public func clone() -> ContentDecoders {
        ContentDecoders(decoders: self.decoders.clone())
    }

    /// These decoders plus `decoder`, which replaces any with the same token.
    public func adding(decoder: any ContentDecoding) -> ContentDecoders {
        var kept = Array[any ContentDecoding]();
        for d in self.decoders {
            if d.token != decoder.token { kept.append(d); }
        }
        kept.append(decoder);
        ContentDecoders(decoders: kept)
    }

    /// True when nothing but `identity` is accepted.
    public var isEmpty: Bool { self.decoders.count == 0 }

    /// The Accept-Encoding header value: every token, in registration order
    /// (`"gzip, deflate, br"`).
    public func acceptEncoding() -> String {
        var value = String();
        for d in self.decoders {
            if value.bytes.count > 0 { value.append(", "); }
            value.append(d.token);
        }
        value
    }

    /// The decoder for `token`, matched case-insensitively. `x-gzip` finds
    /// the `gzip` decoder.
    public func decoder(forToken token: String) -> Optional[any ContentDecoding] {
        let name = if token.equalsCaseInsensitiveAscii("x-gzip") { "gzip" } else { token.lowercased() };
        for d in self.decoders {
            if d.token == name { return .Some(d); }
        }
        .None
    }

    /// Decodes `body` sent with the Content-Encoding header value
    /// `contentEncoding`. A header can list several codings in the order
    /// they were applied (`"deflate, gzip"`); they're undone last to first.
    ///
    /// # Errors
    ///
    /// `Unsupported` for a token with no decoder; otherwise what the
    /// decoder reports (see `ContentDecoding.decode`). The cause is a
    /// `ContentEncodingError` or the codec's own error.
    public func decode(body: &Slice[UInt8], contentEncoding header: String, limit limit: Int64) -> Result[Array[UInt8], IoError] {
        var tokens = Array[String]();
        for part in header.split(by: ",") {
            let token = part.trimmed().toOwned();
            if token.bytes.count > 0 and not token.equalsCaseInsensitiveAscii("identity") {
                tokens.append(token);
            }
        }
        var current = Array[UInt8]();
        current.append(contentsOf: body);
        var i = tokens.count - 1;
        while i >= 0 {
            guard let .Some(decoder) = self.decoder(forToken: tokens(i)) else {
                return .Err(IoError(kind: .Unsupported).caused(by: ContentEncodingError.Unsupported(tokens(i))))
            }
            current = try decoder.decode(current.asSlice(), limit: limit);
            i = i - 1;
        }
        .Ok(current)
    }
}

// ============================================================================
// ENCODING
// ============================================================================

/// A Content-Encoding a server can apply to a response.
public enum ContentEncoding: Equatable {
    case Gzip
    case Deflate

    /// The header token.
    public var token: String {
        match self {
            .Gzip => "gzip",
            .Deflate => "deflate"
        }
    }

    /// Compresses `body` with this encoding at `level`.
    public func encode(body: &Slice[UInt8], level level: CompressionLevel = CompressionLevel.standard) -> Array[UInt8] {
        match self {
            .Gzip => GzipFormat.compress(body, level: level),
            .Deflate => ZlibFormat.compress(body, level: level)
        }
    }

    public func isEqual(to other: ContentEncoding) -> Bool { self.token == other.token }

    /// The encoding to use for a client that sent `acceptEncoding`, picked
    /// from `offered` in preference order, or `None` to send the body as
    /// is. Honours q-values: `gzip;q=0` refuses gzip, and `*` stands for
    /// every coding not listed.
    ///
    /// # Examples
    ///
    /// ```
    /// ContentEncoding.negotiate("deflate, gzip;q=0.5", offered: [.Gzip, .Deflate])  // .Some(.Deflate)
    /// ContentEncoding.negotiate("identity", offered: [.Gzip])                       // .None
    /// ```
    public static func negotiate(acceptEncoding: String, offered offered: Array[ContentEncoding]) -> Optional[ContentEncoding] {
        var best: Optional[ContentEncoding] = .None;
        var bestQuality: Float64 = 0.0;
        for encoding in offered {
            let quality = acceptQuality(acceptEncoding, encoding.token);
            if quality > bestQuality {
                best = .Some(encoding);
                bestQuality = quality;
            }
        }
        best
    }
}

/// The q-value Accept-Encoding `header` gives `token`: its own entry, else
/// the `*` entry, else 0.
func acceptQuality(header: String, token: String) -> Float64 {
    var wildcard: Float64 = 0.0;
    for part in header.split(by: ",") {
        var pieces = part.split(by: ";").iter();
        guard let .Some(rawName) = pieces.next() else { continue; }
        let name = rawName.trimmed().toOwned();
        var quality: Float64 = 1.0;
        while let .Some(param) = pieces.next() {
            let p = param.trimmed();
            if p.starts(with: "q=") or p.starts(with: "Q=") {
                quality = Float64(parsing: p.subslice(from: 2, to: p.bytes.count)) ?? 0.0;
            }
        }
        if name.equalsCaseInsensitiveAscii(token) or (token == "gzip" and name.equalsCaseInsensitiveAscii("x-gzip")) {
            return quality
        }
        if name == "*" { wildcard = quality; }
    }
    wildcard
}
