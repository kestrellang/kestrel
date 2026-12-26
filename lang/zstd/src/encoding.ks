module zstd

import http.encoding.(ContentDecoding, decodeBody)

/// `zstd` Content-Encoding (RFC 8878, RFC 9659), for
/// `ContentDecoders.adding(_:)`. Frames with a window over 8 MiB are
/// refused, as RFC 9659 allows.
///
/// # Examples
///
/// ```
/// let decoders = ContentDecoders.standard().adding(ZstdDecoding());
/// let client = Swoop().contentDecoders(decoders);   // Accept-Encoding: gzip, deflate, br, zstd
/// ```
public struct ZstdDecoding: ContentDecoding {
    public init() {}
    public var token: String { "zstd" }
    public func decode(body: &Slice[UInt8], limit limit: Int64) -> Result[Array[UInt8], IoError] {
        decodeBody(body, with: ZstdDecoder(maxWindowLog: 23), limit: limit)
    }
}
