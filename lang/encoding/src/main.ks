/// Text encodings: base64, base32, hex, percent-encoding, and decoding every charset
/// in the WHATWG Encoding Standard to UTF-8.
///
/// Every codec is a `std.streams.Transform`, so it stacks on any reader or
/// writer with `transformed(by:)`. One-shot helpers cover whole values.
///
/// # Examples
///
/// ```
/// import encoding.(Base64, Charset, TextDecoder)
///
/// let packed = Base64.encode("hello".toBytes());           // "aGVsbG8="
/// let bytes = try Base64.decode(packed);
///
/// // A page served as windows-1252, decoded as it streams in.
/// let charset = Charset(label: "latin1") ?? .UTF8;
/// var page = socket.transformed(by: TextDecoder(charset));
/// let html = try page.readText();
/// ```
module encoding
