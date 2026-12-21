module encoding

/// Errors from decoding malformed input.
@derive(Equatable)
public enum EncodingError {
    /// A byte that can't appear where it did, such as `!` in base64 or an
    /// odd byte in hex. `offset` counts bytes from the start of the input.
    case InvalidByte(byte: UInt8, offset: Int64)

    /// The input stopped partway through a unit, such as half a hex pair
    /// or a single base64 character.
    case UnexpectedEnd

    /// Bytes that don't form a character in the charset. Only a
    /// `TextDecoder` made with `fatal: true` reports this; otherwise each
    /// such sequence decodes to U+FFFD.
    case Malformed(offset: Int64)

    /// A short lowercase message, such as `"encoding: invalid byte 0x21 at 4"`.
    public func description() -> String {
        let reason = match self {
            .InvalidByte(byte: byte, offset: offset) => "invalid byte 0x\(hexByte(byte)) at \(offset)",
            .UnexpectedEnd => "unexpected end of input",
            .Malformed(offset: offset) => "malformed input at \(offset)"
        };
        "encoding: \(reason)"
    }
}

extend EncodingError: Error {
    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}

/// Two uppercase hex digits for `byte`.
func hexByte(byte: UInt8) -> String {
    let ascii: [UInt8] = [hexDigit(byte >> 4, uppercase: true), hexDigit(byte & 0x0F, uppercase: true)];
    String(fromUtf8Unchecked: ascii)
}
