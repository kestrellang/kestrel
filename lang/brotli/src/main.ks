/// Brotli decompression (RFC 7932) in pure Kestrel, as browsers and servers
/// use for `Content-Encoding: br`.
///
/// `BrotliDecoder` is a `std.streams.Transform`, so it decodes streams of
/// any size through `transformed(by:)`. `Brotli.decompress` decodes a
/// whole buffer. There is no encoder.
///
/// # Examples
///
/// ```
/// import brotli.(Brotli, BrotliDecoder)
///
/// let page = try Brotli.decompress(body);
///
/// var reader = try File.open("archive.br").buffered().transformed(by: BrotliDecoder());
/// let text = try reader.readText();
/// ```
module brotli

/// One-shot Brotli decoding.
public struct Brotli {
    /// Decodes a complete Brotli stream.
    public static func decompress(data: &Slice[UInt8]) -> Result[Array[UInt8], BrotliError] {
        var decoder = BrotliDecoder();
        var output = try decoder.transformAll(data);
        output.append(contentsOf: try decoder.finishAll());
        .Ok(output)
    }
}
