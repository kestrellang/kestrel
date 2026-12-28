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
            var partReader = DERReader(bytes: part);
            var attributes = DERReader(bytes: try partReader.read(DERTag.setOf));
            if attributes.isAtEnd { throw CryptoError.InvalidEncoding; }
            while not attributes.isAtEnd {
                var attribute = try attributes.readSequence();
                let name = try readIdentifier(attribute);
                guard let some tag = attribute.nextTag else { throw CryptoError.InvalidEncoding; }
                values.append((name, attributeText(tag, try attribute.read(tag))));
                try attribute.finish();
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

/// Reads an OBJECT IDENTIFIER.
func readIdentifier(mutating reader: DERReader) -> ObjectIdentifier throws CryptoError {
    guard let some identifier = ObjectIdentifier(bytes: try reader.readObjectIdentifier()) else { throw CryptoError.InvalidEncoding; }
    return .Ok(identifier);
}

/// An attribute's value as text, or `#` and its bytes in hex if it isn't
/// a kind of text this knows or isn't valid as that kind.
func attributeText(tag: UInt8, contents: Array[UInt8]) -> String {
    if tag == DERTag.utf8String or tag == DERTag.printableString or tag == DERTag.ia5String {
        if let some text = String(fromUtf8: contents) { return text; }
    }
    "#\(DigestOutput(bytes: contents).hexString)"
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
