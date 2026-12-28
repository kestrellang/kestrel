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
/// var reader = (try File.open("archive.br")).buffered().transformed(by: BrotliDecoder());
/// let text = try reader.readText();
/// ```
module brotli
