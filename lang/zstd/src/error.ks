module zstd

import zstd.ffi.(ZSTD_isError, ZSTD_getErrorName)

/// Why libzstd refused a stream, or the stream stopped early.
public enum ZstdError: Error, Equatable {
    /// libzstd reported an error: corrupt data, a checksum mismatch, a
    /// window larger than allowed, and so on. `message` is its description.
    case Library(String)
    /// The input stopped in the middle of a frame.
    case UnexpectedEnd
    /// libzstd couldn't allocate a context.
    case OutOfMemory

    /// A short, lowercase explanation.
    public func description() -> String {
        match self {
            .Library(message) => "zstd: \(message.lowercased())",
            .UnexpectedEnd => "zstd: unexpected end of stream",
            .OutOfMemory => "zstd: out of memory"
        }
    }

    public func isEqual(to other: ZstdError) -> Bool {
        self.description() == other.description()
    }

    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}

/// `.Err` with libzstd's description when `code` is an error code, else `code`.
func checked(code: Int64) -> Result[Int64, ZstdError] {
    if unsafe ZSTD_isError(code) == 0 { return .Ok(code) }
    let name = unsafe ZSTD_getErrorName(code);
    if name.isNull { return .Err(.Library("error \(code)")) }
    .Err(.Library(String(from: CString(raw: name.cast[UInt8]()))))
}
