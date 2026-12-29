module x509

import crypto.bytes.(ByteValue)
import crypto.der.(DERReader, DERTag)
import crypto.digest.(DigestOutput)
import crypto.error.(CryptoError)

/// Who a certificate is about or who issued it, such as
/// `CN=Example Root,O=Example Inc,C=US`.
///
/// This is for showing to people. Which hosts a certificate is for is in
/// its `dnsNames` and `ipAddresses`, never here.
public struct DistinguishedName: Equatable, Hashable, Formattable {
    /// The whole Name, as DER. Issuers are matched by comparing this.
    private var encoded: Array[UInt8];
    /// The DER of each RelativeDistinguishedName, for name constraints.
    var parts: Array[Array[UInt8]];
    private var values: Array[(ObjectIdentifier, String)];

    init(encoded encoded: Array[UInt8], parts parts: Array[Array[UInt8]], values values: Array[(ObjectIdentifier, String)]) {
        self.encoded = encoded;
        self.parts = parts;
        self.values = values;
    }

    /// Reads a Name (RFC 5280 §4.1.2.4).
    static func reading(mutating from reader: DERReader) -> DistinguishedName throws CryptoError {
        let encoded = try reader.readRawElement();
        var outer = DERReader(bytes: encoded);
        var sets = try outer.readSequence();
        var parts: [[UInt8]] = [];
        var values: [(ObjectIdentifier, String)] = [];
        while not sets.isAtEnd {
            let part = try sets.readRawElement();
            for (name, value) in try attributes(of: part) {
                values.append((name, value.text ?? "#\(DigestOutput(bytes: value.contents).hexString)"));
            }
            parts.append(part);
        }
        return .Ok(DistinguishedName(encoded: encoded, parts: parts, values: values));
    }

    /// Every attribute with its value, in the order they are stored: usually
    /// from the country down to the common name.
    public var attributes: Array[(ObjectIdentifier, String)] { self.values }

    /// The name as DER.
    public var derRepresentation: Array[UInt8] { self.encoded }

    /// Whether the name has no attributes.
    public var isEmpty: Bool { self.values.isEmpty }

    /// The common name (CN).
    public var commonName: String? { self.value(of: nameAttribute(3)) }

    /// The organization (O).
    public var organization: String? { self.value(of: nameAttribute(10)) }

    /// The country (C), as two letters.
    public var country: String? { self.value(of: nameAttribute(6)) }

    /// The last value of `attribute`, which is the most specific one.
    public func value(of attribute: ObjectIdentifier) -> String? {
        var found: String? = null;
        for (name, value) in self.values {
            if name == attribute { found = value; }
        }
        found
    }

    public func isEqual(to other: DistinguishedName) -> Bool { self.encoded == other.encoded }

    public func hash[H](mutating into hasher: H) where H: Hasher { hasher.write(self.encoded.asSlice()); }

    /// The text form of RFC 4514, most specific attribute first.
    public func description() -> String {
        var fields: [String] = [];
        for (name, value) in self.values.iter().reversed() {
            fields.append("\(attributeLabel(name))=\(escapedAttribute(value))");
        }
        fields.joined(by: ",")
    }

    /// Writes `description()`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.description(), options)
    }
}

/// Whether `rule` might stand for the same part of a name as `part`: every
/// attribute in it is there, going by what the text means and not how it is
/// stored. In doubt, such as with other scripts, it is.
func mayBeSamePart(part: Array[UInt8], rule: Array[UInt8]) -> Bool {
    guard let .Ok(found) = attributes(of: part) else { return true; }
    guard let .Ok(needed) = attributes(of: rule) else { return true; }
    for (name, value) in needed {
        var isThere = false;
        for (otherName, other) in found {
            if name == otherName and mayBeSameText(value.text, other.text) { isThere = true; }
        }
        if not isThere { return false; }
    }
    true
}

/// Compares without regard to case and to how many spaces there are. Null
/// is text in an encoding that isn't read here.
func mayBeSameText(a: String?, b: String?) -> Bool {
    guard let some a = a else { return true; }
    guard let some b = b else { return true; }
    guard let some first = foldedASCII(a) else { return true; }
    guard let some second = foldedASCII(b) else { return true; }
    first == second
}

/// `text` in lowercase with single spaces and none around it, or null if it
/// has characters outside ASCII.
func foldedASCII(text: String) -> Array[UInt8]? {
    var out: [UInt8] = [];
    var pendingSpace = false;
    for c in text.bytes {
        if c >= 0x80 { return null; }
        // Control characters are as good as spaces here.
        if c <= 0x20 or c == 0x7f { pendingSpace = not out.isEmpty; continue; }
        if pendingSpace { out.append(0x20); pendingSpace = false; }
        out.append(if c >= 0x41 and c <= 0x5a { c + 0x20 } else { c });
    }
    out
}

/// Reads an OBJECT IDENTIFIER.
func readIdentifier(mutating reader: DERReader) -> ObjectIdentifier throws CryptoError {
    guard let some identifier = ObjectIdentifier(bytes: try reader.readObjectIdentifier()) else { throw CryptoError.InvalidEncoding; }
    return .Ok(identifier);
}

/// The attributes in one RelativeDistinguishedName.
func attributes(of part: Array[UInt8]) -> Array[(ObjectIdentifier, AttributeValue)] throws CryptoError {
    var reader = DERReader(bytes: part);
    var fields = DERReader(bytes: try reader.read(DERTag.setOf));
    if fields.isAtEnd { throw CryptoError.InvalidEncoding; }
    var out: [(ObjectIdentifier, AttributeValue)] = [];
    while not fields.isAtEnd {
        var attribute = try fields.readSequence();
        let name = try readIdentifier(attribute);
        guard let some tag = attribute.nextTag else { throw CryptoError.InvalidEncoding; }
        out.append((name, AttributeValue(tag: tag, contents: try attribute.read(tag))));
        try attribute.finish();
    }
    return .Ok(out);
}

struct AttributeValue {
    var tag: UInt8
    var contents: Array[UInt8]

    /// Null if it isn't a kind of text this knows or isn't valid as that
    /// kind.
    var text: String? {
        if self.tag != DERTag.utf8String and self.tag != DERTag.printableString and self.tag != DERTag.ia5String { return null; }
        String(fromUtf8: self.contents)
    }
}

/// The short names of RFC 4514 §3 and the ones in common use, or the
/// dotted identifier.
func attributeLabel(name: ObjectIdentifier) -> String {
    let bytes = name.bytes;
    if bytes == [0x09, 0x92, 0x26, 0x89, 0x93, 0xf2, 0x2c, 0x64, 0x01, 0x19] { return "DC"; }
    if name == emailAttribute { return "emailAddress"; }
    if bytes.count != 3 or bytes(0) != 0x55 or bytes(1) != 0x04 { return name.description(); }
    match bytes(2) {
        3 => "CN",
        5 => "SERIALNUMBER",
        6 => "C",
        7 => "L",
        8 => "ST",
        9 => "STREET",
        10 => "O",
        11 => "OU",
        _ => name.description()
    }
}

/// `value` with the characters escaped that would end or change it
/// (RFC 4514 §2.4), and control characters, so that a certificate can't
/// forge lines in a log.
func escapedAttribute(value: String) -> String {
    let bytes = value.toBytes();
    var out: [UInt8] = [];
    for i in 0..<bytes.count {
        let c = bytes(i);
        if c < 0x20 or c == 0x7f {
            out.append(0x5c);
            out.append(contentsOf: DigestOutput(bytes: [c]).hexString.toBytes());
            continue;
        }
        let edgeSpace = c == 0x20 and (i == 0 or i == bytes.count - 1);
        // " + , ; < = > \
        let special = c == 0x22 or c == 0x2b or c == 0x2c or c == 0x3b or (c >= 0x3c and c <= 0x3e) or c == 0x5c;
        if special or edgeSpace { out.append(0x5c); }
        out.append(c);
    }
    String(fromUtf8Unchecked: out)
}

/// `1.2.840.113549.1.9.1`: a mail address in a name.
let emailAttribute: ObjectIdentifier = ObjectIdentifier(known: [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x01])
