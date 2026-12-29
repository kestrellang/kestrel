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

    /// Parses the dotted form, such as `"1.3.6.1.5.5.7.3.1"`. Null if it is
    /// malformed or a number needs more than 62 bits.
    public init(parsing text: &StringSlice)? {
        var numbers: [Int64] = [];
        for part in text.split(by: ".") {
            let parsed = dottedNumber(part.toOwned());
            guard let some number = parsed else { return null; }
            numbers.append(number);
        }
        if numbers.count < 2 or numbers(0) > 2 { return null; }
        if numbers(0) < 2 and numbers(1) > 39 { return null; }
        var bytes = base128(40 * numbers(0) + numbers(1));
        for number in numbers(2..) { bytes.append(contentsOf: base128(number)); }
        self.storage = bytes;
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

/// A number of a dotted identifier: digits without leading zeros, so that a
/// value has one spelling.
func dottedNumber(text: String) -> Int64? {
    let digits = text.toBytes();
    if digits.isEmpty or (digits.count > 1 and digits(0) == 0x30) { return null; }
    for c in digits {
        if c < 0x30 or c > 0x39 { return null; }
    }
    guard let some number = Int64(parsing: text) else { return null; }
    if number >= 1 << 62 { return null; }
    number
}

/// `value` in groups of 7 bits, all but the last with the high bit set.
func base128(value: Int64) -> Array[UInt8] {
    var out: [UInt8] = [UInt8(truncating: value & 0x7f)];
    var rest = value >> 7;
    while rest > 0 {
        out.prepend(UInt8(truncating: rest & 0x7f) | 0x80);
        rest = rest >> 7;
    }
    out
}

/// `2.5.29.number`: the standard extensions (RFC 5280 §4.2.1).
func standardExtension(number: UInt8) -> ObjectIdentifier { ObjectIdentifier(known: [0x55, 0x1d, number]) }

/// `2.5.4.number`: name attributes (RFC 5280 §A.1).
func nameAttribute(number: UInt8) -> ObjectIdentifier { ObjectIdentifier(known: [0x55, 0x04, number]) }
