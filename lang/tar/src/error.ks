module tar

/// What was wrong with an archive or an entry. Reaches the caller as the
/// `cause()` of an `IoError`: `InvalidData` for a malformed archive,
/// `PermissionDenied` for an entry extraction refuses.
public enum TarError: Error {
    /// A header block failed its checksum or held a malformed field.
    case InvalidHeader(String)
    /// A PAX extended header couldn't be parsed.
    case InvalidPax(String)
    /// The archive ended inside an entry's data or a header.
    case Truncated
    /// An entry's path or link target would land outside the extraction
    /// directory: absolute, or climbing out with `..`.
    case UnsafePath(String)
    /// The data written for an entry didn't match the size in its header.
    case SizeMismatch(String)

    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        let text = match self {
            .InvalidHeader(why) => "tar: invalid header: \(why)",
            .InvalidPax(why) => "tar: invalid PAX header: \(why)",
            .Truncated => "tar: archive ends inside an entry",
            .UnsafePath(path) => "tar: refusing unsafe path \"\(path)\"",
            .SizeMismatch(path) => "tar: data for \"\(path)\" doesn't match its header size"
        };
        writer.pad(text, options)
    }
}

/// An `IoError` of `kind` caused by `error`.
func tarError(kind: IoErrorKind, error: TarError) -> IoError {
    IoError(kind: kind).caused(by: error)
}

func invalid(error: TarError) -> IoError {
    tarError(.InvalidData, error)
}
