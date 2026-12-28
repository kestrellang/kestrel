module x509

/// An object identifier, such as `2.5.29.17`: the numbers that name
/// algorithms, name attributes and extensions in certificates.
public struct ObjectIdentifier: Equatable, Hashable, Formattable {
    /// The DER contents: base 128, most significant first.
    private var storage: Array[UInt8];

    /// Creates an identifier from its DER contents, without tag and length.
    /// Null if they are malformed.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.isEmpty or bytes(bytes.count - 1) & 0x80 != 0 { return null; }
        // No number starts with a padding byte or needs more than 63 bits.
        var length = 0;
        for i in 0..<bytes.count {
            if length == 0 and bytes(i) == 0x80 { return null; }
            length = if bytes(i) & 0x80 != 0 { length + 1 } else { 0 };
            if length == 9 { return null; }
        }
        self.storage = bytes.toOwned();
    }

    /// An identifier known to be well-formed.
    init(known bytes: Array[UInt8]) { self.storage = bytes; }

    /// The DER contents, without tag and length.
    public var bytes: Array[UInt8] { self.storage }

    public func isEqual(to other: ObjectIdentifier) -> Bool { self.storage == other.storage }

    public func hash[H](mutating into hasher: H) where H: Hasher { hasher.write(self.storage.asSlice()); }

    /// The dotted form, such as `"2.5.29.17"`.
    public func description() -> String {
        var out = "";
        var value = 0;
        for byte in self.storage {
            value = (value << 7) | Int64(from: byte & 0x7f);
            if byte & 0x80 != 0 { continue; }
            if out.isEmpty {
                // The first two numbers share one: 40 × first + second.
                let first = if value < 80 { value / 40 } else { 2 };
                out = "\(first).\(value - 40 * first)";
            } else {
                out = "\(out).\(value)";
            }
            value = 0;
        }
        out
    }

    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}

/// `2.5.29.number`: the standard extensions (RFC 5280 §4.2.1).
func standardExtension(number: UInt8) -> ObjectIdentifier { ObjectIdentifier(known: [0x55, 0x1d, number]) }

/// `2.5.4.number`: name attributes (RFC 5280 §A.1).
func nameAttribute(number: UInt8) -> ObjectIdentifier { ObjectIdentifier(known: [0x55, 0x04, number]) }
