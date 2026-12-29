module crypto.der

import crypto.error.(CryptoError)

/// The DER tags that keys and certificates use (X.690 §8). All of them fit
/// in one byte.
public struct DERTag {
    public static var boolean: UInt8 { 0x01 }
    public static var integer: UInt8 { 0x02 }
    public static var bitString: UInt8 { 0x03 }
    public static var octetString: UInt8 { 0x04 }
    public static var nullValue: UInt8 { 0x05 }
    public static var objectIdentifier: UInt8 { 0x06 }
    public static var utf8String: UInt8 { 0x0c }
    public static var printableString: UInt8 { 0x13 }
    public static var ia5String: UInt8 { 0x16 }
    public static var utcTime: UInt8 { 0x17 }
    public static var generalizedTime: UInt8 { 0x18 }
    public static var sequence: UInt8 { 0x30 }
    public static var setOf: UInt8 { 0x31 }

    /// The constructed, context-specific tag `[number]` (EXPLICIT fields).
    public static func context(number: UInt8) -> UInt8 { 0xa0 | number }

    /// The primitive, context-specific tag `[number]` (IMPLICIT fields that
    /// hold a string, a number or bits).
    public static func primitiveContext(number: UInt8) -> UInt8 { 0x80 | number }
}

/// A strict reader for DER (X.690), the binary encoding under PEM keys.
///
/// It walks one level of tag-length-value elements; a nested SEQUENCE comes
/// back as its own reader. DER has exactly one encoding per value, and the
/// reader enforces that: indefinite and non-minimal lengths, padded
/// integers and trailing bytes all throw `.InvalidEncoding`, so two
/// different byte strings can never parse to the same key.
///
/// # Examples
///
/// ```
/// var reader = DERReader(bytes: der);
/// var sequence = try reader.readSequence();
/// let modulus = try sequence.readUnsignedInteger();
/// let exponent = try sequence.readUnsignedInteger();
/// try sequence.finish();
/// try reader.finish();
/// ```
public struct DERReader {
    private var data: Array[UInt8];
    private var position: Int64;

    /// A reader over all of `bytes`.
    public init(bytes bytes: &Slice[UInt8]) {
        self.data = bytes.toOwned();
        self.position = 0;
    }

    /// Whether every byte has been consumed.
    public var isAtEnd: Bool { self.position >= self.data.count }

    /// The tag of the next element, or null at the end.
    public var nextTag: UInt8? {
        if self.isAtEnd { return null; }
        self.data(self.position)
    }

    /// Throws `.InvalidEncoding` unless every byte has been consumed.
    /// Call it after the last expected field.
    public func finish() -> () throws CryptoError {
        if not self.isAtEnd { throw CryptoError.InvalidEncoding; }
        return .Ok(());
    }

    /// Reads the next element, which must have `tag`, and returns its
    /// contents.
    public mutating func read(tag: UInt8) -> Array[UInt8] throws CryptoError {
        guard let some next = self.nextTag else { throw CryptoError.InvalidEncoding; }
        if next != tag { throw CryptoError.InvalidEncoding; }
        self.position += 1;
        let length = try self.readLength();
        if length > self.data.count - self.position { throw CryptoError.InvalidEncoding; }
        var contents: [UInt8] = [];
        contents.append(contentsOf: self.data(self.position..<(self.position + length)));
        self.position += length;
        return .Ok(contents);
    }

    /// Reads a whole element, tag and length included, as raw bytes.
    /// For fields that are passed along without being interpreted.
    public mutating func readRawElement() -> Array[UInt8] throws CryptoError {
        guard let some tag = self.nextTag else { throw CryptoError.InvalidEncoding; }
        let start = self.position;
        let _ = try self.read(tag);
        var raw: [UInt8] = [];
        raw.append(contentsOf: self.data(start..<self.position));
        return .Ok(raw);
    }

    /// Reads a SEQUENCE and returns a reader over its fields.
    public mutating func readSequence() -> DERReader throws CryptoError {
        return .Ok(DERReader(bytes: try self.read(DERTag.sequence)));
    }

    /// Reads a constructed context-specific element `[number]` and returns
    /// a reader over what it wraps.
    public mutating func readContext(number: UInt8) -> DERReader throws CryptoError {
        return .Ok(DERReader(bytes: try self.read(DERTag.context(number))));
    }

    /// Reads a BOOLEAN, which DER writes as `0x00` or `0xff`.
    public mutating func readBoolean() -> Bool throws CryptoError {
        let contents = try self.read(DERTag.boolean);
        if contents.count != 1 { throw CryptoError.InvalidEncoding; }
        if contents(0) != 0 and contents(0) != 0xff { throw CryptoError.InvalidEncoding; }
        return .Ok(contents(0) != 0);
    }

    /// Reads a non-negative INTEGER as its big-endian magnitude, without
    /// the sign-padding zero. Zero is one `0x00` byte. A negative or
    /// non-minimal INTEGER throws.
    public mutating func readUnsignedInteger() -> Array[UInt8] throws CryptoError {
        let contents = try self.read(DERTag.integer);
        if contents.isEmpty { throw CryptoError.InvalidEncoding; }
        if contents(0) & 0x80 != 0 { throw CryptoError.InvalidEncoding; }
        if contents.count == 1 { return .Ok(contents); }
        if contents(0) != 0 { return .Ok(contents); }
        // A leading zero is only legal as sign padding for a high bit.
        if contents(1) & 0x80 == 0 { throw CryptoError.InvalidEncoding; }
        var magnitude: [UInt8] = [];
        magnitude.append(contentsOf: contents(1..));
        return .Ok(magnitude);
    }

    /// Reads a small non-negative INTEGER, such as a version field.
    public mutating func readSmallInteger() -> Int64 throws CryptoError {
        let magnitude = try self.readUnsignedInteger();
        if magnitude.count > 4 { throw CryptoError.InvalidEncoding; }
        var value: Int64 = 0;
        for byte in magnitude { value = (value << 8) | Int64(from: byte); }
        return .Ok(value);
    }

    /// Reads an OBJECT IDENTIFIER as its encoded contents, to compare
    /// against a known OID's bytes.
    public mutating func readObjectIdentifier() -> Array[UInt8] throws CryptoError {
        let contents = try self.read(DERTag.objectIdentifier);
        if contents.isEmpty { throw CryptoError.InvalidEncoding; }
        return .Ok(contents);
    }

    /// Reads an OCTET STRING.
    public mutating func readOctetString() -> Array[UInt8] throws CryptoError {
        return self.read(DERTag.octetString);
    }

    /// Reads a BIT STRING that is a whole number of bytes (no unused
    /// bits), which is the only kind key formats use.
    public mutating func readBitString() -> Array[UInt8] throws CryptoError {
        let contents = try self.read(DERTag.bitString);
        if contents.isEmpty { throw CryptoError.InvalidEncoding; }
        if contents(0) != 0 { throw CryptoError.InvalidEncoding; }
        var bits: [UInt8] = [];
        bits.append(contentsOf: contents(1..));
        return .Ok(bits);
    }

    /// Reads a NULL.
    public mutating func readNull() -> () throws CryptoError {
        let contents = try self.read(DERTag.nullValue);
        if not contents.isEmpty { throw CryptoError.InvalidEncoding; }
        return .Ok(());
    }

    /// Reads a definite length: one byte below 128, otherwise `0x80 | n`
    /// followed by `n` big-endian bytes, in the shortest form.
    private mutating func readLength() -> Int64 throws CryptoError {
        if self.isAtEnd { throw CryptoError.InvalidEncoding; }
        let first = self.data(self.position);
        self.position += 1;
        if first < 0x80 { return .Ok(Int64(from: first)); }
        let count = Int64(from: first & 0x7f);
        // 0 is the indefinite form (BER only); 4 bytes already covers 4 GiB.
        if count == 0 or count > 4 { throw CryptoError.InvalidEncoding; }
        if count > self.data.count - self.position { throw CryptoError.InvalidEncoding; }
        var length: Int64 = 0;
        for i in 0..<count {
            length = (length << 8) | Int64(from: self.data(self.position + i));
        }
        self.position += count;
        // Shortest form: no leading zero byte, and long form only from 128.
        if length < 0x80 { throw CryptoError.InvalidEncoding; }
        if length < (1 << (8 * (count - 1))) { throw CryptoError.InvalidEncoding; }
        return .Ok(length);
    }
}

/// Builds DER (X.690) elements. Every function returns one complete
/// element, so they nest: `DER.sequence(DER.integer(n) + DER.integer(e))`.
public struct DER {
    /// One element: `tag`, the shortest definite length, then `contents`.
    public static func element(tag: UInt8, contents: &Slice[UInt8]) -> Array[UInt8] {
        var out: [UInt8] = [tag];
        let length = contents.count;
        if length < 0x80 {
            out.append(UInt8(truncating: length));
        } else {
            var lengthBytes: [UInt8] = [];
            var rest = length;
            while rest > 0 {
                lengthBytes.insert(UInt8(truncating: rest & 0xff), at: 0);
                rest = rest >> 8;
            }
            out.append(0x80 | UInt8(truncating: lengthBytes.count));
            out.append(contentsOf: lengthBytes);
        }
        out.append(contentsOf: contents);
        out
    }

    /// A SEQUENCE of already-encoded fields, concatenated in `fields`.
    public static func sequence(fields: &Slice[UInt8]) -> Array[UInt8] {
        DER.element(DERTag.sequence, fields)
    }

    /// A constructed context-specific element `[number]` around `contents`.
    public static func context(number: UInt8, contents: &Slice[UInt8]) -> Array[UInt8] {
        DER.element(DERTag.context(number), contents)
    }

    /// A non-negative INTEGER from a big-endian magnitude. Leading zeros
    /// are dropped and a sign-padding zero is added when needed.
    public static func unsignedInteger(magnitude: &Slice[UInt8]) -> Array[UInt8] {
        var start: Int64 = 0;
        while start < magnitude.count - 1 and magnitude(start) == 0 { start += 1; }
        var contents: [UInt8] = [];
        if magnitude.count == 0 or magnitude(start) & 0x80 != 0 { contents.append(0); }
        contents.append(contentsOf: magnitude(start..));
        DER.element(DERTag.integer, contents)
    }

    /// An OBJECT IDENTIFIER from its encoded contents.
    public static func objectIdentifier(encoded: &Slice[UInt8]) -> Array[UInt8] {
        DER.element(DERTag.objectIdentifier, encoded)
    }

    /// An OCTET STRING.
    public static func octetString(bytes: &Slice[UInt8]) -> Array[UInt8] {
        DER.element(DERTag.octetString, bytes)
    }

    /// A BIT STRING holding whole bytes (no unused bits).
    public static func bitString(bytes: &Slice[UInt8]) -> Array[UInt8] {
        var contents: [UInt8] = [0];
        contents.append(contentsOf: bytes);
        DER.element(DERTag.bitString, contents)
    }

    /// A NULL.
    public static func nullElement() -> Array[UInt8] { [DERTag.nullValue, 0] }
}
