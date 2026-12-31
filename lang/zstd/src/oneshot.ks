module zstd

// One-shot helpers. (src/main.ks holds only the package docs: flock treats
// it as a binary entry point and leaves it out when compiling dependents.)

/// One-shot Zstandard.
public struct Zstd {
    /// Compresses `data` into one frame at `level` (see `ZstdEncoder`).
    public static func compress(data: &Slice[UInt8], level level: Int64 = 3) -> Result[Array[UInt8], ZstdError] {
        var encoder = ZstdEncoder(level: level);
        var output = try encoder.transformAll(data);
        output.append(contentsOf: try encoder.finishAll());
        .Ok(output)
    }

    /// Decompresses one or more concatenated frames.
    public static func decompress(data: &Slice[UInt8]) -> Result[Array[UInt8], ZstdError] {
        var decoder = ZstdDecoder();
        var output = try decoder.transformAll(data);
        output.append(contentsOf: try decoder.finishAll());
        .Ok(output)
    }
}
