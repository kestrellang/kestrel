module brotli

/// Why a Brotli stream couldn't be decoded.
public enum BrotliError: Error, Equatable {
    /// The stream stopped before its last meta-block.
    case UnexpectedEnd
    /// Bytes follow the end of the stream.
    case TrailingData
    /// Padding bits that must be zero weren't.
    case InvalidPadding
    /// The window size is reserved, or is large-window Brotli, which RFC
    /// 7932 doesn't cover.
    case InvalidWindowSize
    /// A meta-block or metadata header is malformed.
    case InvalidMetaBlockHeader
    /// A prefix code is over- or under-subscribed, or names a symbol twice.
    case InvalidPrefixCode
    /// A context map names a tree that doesn't exist, or overruns.
    case InvalidContextMap
    /// A block switch names a block type that doesn't exist.
    case InvalidBlockSwitch
    /// A back-reference distance is zero or negative.
    case InvalidDistance
    /// A static dictionary reference has a bad length or transform.
    case InvalidDictionaryReference
    /// A copy runs past the end of its meta-block.
    case MetaBlockOverflow
    /// Internal: the buffered input ran out mid-meta-block. Never returned.
    case NeedInput

    /// A short, lowercase explanation.
    public func description() -> String {
        match self {
            .UnexpectedEnd => "brotli: unexpected end of stream",
            .TrailingData => "brotli: data after end of stream",
            .InvalidPadding => "brotli: non-zero padding bits",
            .InvalidWindowSize => "brotli: invalid window size",
            .InvalidMetaBlockHeader => "brotli: invalid meta-block header",
            .InvalidPrefixCode => "brotli: invalid prefix code",
            .InvalidContextMap => "brotli: invalid context map",
            .InvalidBlockSwitch => "brotli: invalid block switch",
            .InvalidDistance => "brotli: invalid distance",
            .InvalidDictionaryReference => "brotli: invalid dictionary reference",
            .MetaBlockOverflow => "brotli: copy past end of meta-block",
            .NeedInput => "brotli: need more input"
        }
    }

    public func isEqual(to other: BrotliError) -> Bool {
        self.description() == other.description()
    }

    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}
