module brotli

// One-shot helpers. (src/main.ks holds only the package docs: flock treats
// it as a binary entry point and leaves it out when compiling dependents.)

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
