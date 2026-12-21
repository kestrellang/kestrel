/// Response compression: opt-in gzip or deflate for text responses.

module perch

import http.encoding.(ContentEncoding)
import deflate.(CompressionLevel)

/// When and how `App.compressingResponses` compresses a response.
///
/// Off unless asked for: compression costs CPU on every response, and
/// compressing a page that mixes secrets with attacker-chosen text leaks
/// the secret through the compressed size (BREACH). Enable it for apps
/// where that doesn't apply.
///
/// A response is compressed when all of these hold:
/// - the client's `Accept-Encoding` allows one of `encodings`,
/// - its `Content-Type` is text: `text/*`, JSON, JavaScript, XML or SVG,
/// - its body is at least `minimumSize` bytes,
/// - it has no `Content-Encoding` yet, and no `Cache-Control: no-transform`,
/// - its status isn't 1xx, 204 or 304.
///
/// # Examples
///
/// ```
/// let app = App(ctx).compressingResponses(ResponseCompression(minimumSize: 512));
/// ```
public struct ResponseCompression: Cloneable {
    /// Bodies smaller than this many bytes go out as they are. Below about
    /// 1 KB the headers and framing eat most of the saving.
    public var minimumSize: Int64
    /// The encodings to offer, in order of preference.
    public var encodings: Array[ContentEncoding]
    /// The compression level; 6 is zlib's default.
    public var level: CompressionLevel

    /// @name Defaults
    /// gzip then deflate, at level 6, for bodies of 1 KB and up.
    public init(minimumSize minimumSize: Int64 = 1024, level level: CompressionLevel = CompressionLevel.standard) {
        self.minimumSize = minimumSize;
        self.encodings = [ContentEncoding.Gzip, ContentEncoding.Deflate];
        self.level = level;
    }

    public func clone() -> ResponseCompression {
        var copy = ResponseCompression(minimumSize: self.minimumSize, level: self.level);
        copy.encodings = self.encodings.clone();
        copy
    }

    /// `response`, compressed for `request` when the rules above allow.
    /// A compressible response also gets `Vary: Accept-Encoding`, whether
    /// or not this client got it compressed, so caches keep the variants
    /// apart.
    public func apply(to response: Response, for request: Request) -> Response {
        if not isCompressible(response) {
            return response
        }
        var result = response;
        result.headers.add("Vary", "Accept-Encoding");
        if result.bodyContent.bytes.count < self.minimumSize {
            return result
        }
        let accept = request.header("Accept-Encoding") ?? String();
        guard let .Some(encoding) = ContentEncoding.negotiate(accept, offered: self.encodings) else {
            return result
        }
        result.encodedBody = .Some(encoding.encode(result.bodyContent.bytes, level: self.level));
        result.headers.setValue("Content-Encoding", encoding.token);
        result
    }
}

/// True for a response whose type and headers allow compressing it.
func isCompressible(response: Response) -> Bool {
    let status = response.status.code;
    if status < 200 or status == 204 or status == 304 {
        return false
    }
    if response.encodedBody.isSome or response.headers.has("Content-Encoding") {
        return false
    }
    if let .Some(cacheControl) = response.headers.value(forName: "Cache-Control") {
        if cacheControl.lowercased().contains("no-transform") { return false; }
    }
    guard let .Some(contentType) = response.headers.value(forName: "Content-Type") else {
        return false
    }
    isTextType(contentType)
}

/// True for a MIME type that compresses well: text, JSON, JavaScript, XML
/// and SVG. Images, video and archives are already compressed.
func isTextType(contentType: String) -> Bool {
    let full = contentType.lowercased();
    let mime = match full.firstIndex(of: ";") {
        .Some(i) => full.asSlice().subslice(from: 0, to: i.value).trimmed().toOwned(),
        .None => full.asSlice().trimmed().toOwned()
    };
    if mime.starts(with: "text/") { return true; }
    if mime.ends(with: "+json") or mime.ends(with: "+xml") { return true; }
    mime == "application/json" or mime == "application/javascript" or mime == "application/xml"
        or mime == "application/x-www-form-urlencoded" or mime == "image/svg+xml"
}
