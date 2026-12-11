/// Zstandard (RFC 8878) compression and decompression over the system
/// libzstd, plus `zstd` Content-Encoding for http, swoop and perch.
///
/// `ZstdDecoder` and `ZstdEncoder` are `std.streams.Transform`s, so they
/// wrap any reader or writer. `Zstd` has one-shot helpers.
///
/// # Examples
///
/// ```
/// import zstd.(Zstd, ZstdDecoding)
///
/// let packed = try Zstd.compress(data, level: 19);
/// let unpacked = try Zstd.decompress(packed);
///
/// let client = Swoop().contentDecoders(ContentDecoders.standard().adding(ZstdDecoding()));
/// ```
module zstd
