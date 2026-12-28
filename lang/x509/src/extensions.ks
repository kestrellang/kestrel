module x509

import crypto.der.(DERReader, DERTag)
import crypto.digest.(DigestOutput)
import crypto.error.(CryptoError)
import std.network.(IpAddress, Ipv4Address, Ipv6Address)

/// Whether a certificate belongs to an authority (RFC 5280 §4.2.1.9).
@derive(Equatable)
public struct BasicConstraints {
    /// Whether the certificate may issue others.
    public let isAuthority: Bool
    /// How many further authorities may follow it in a chain. Null is any
    /// number.
    public let maximumDepth: Int64?

    static func decoding(der: &Slice[UInt8]) -> BasicConstraints throws CryptoError {
        var outer = DERReader(bytes: der);
        var fields = try outer.readSequence();
        try outer.finish();
        var isAuthority = false;
        if fields.nextTag == DERTag.boolean { isAuthority = try fields.readBoolean(); }
        var depth: Int64? = null;
        if not fields.isAtEnd { depth = try fields.readSmallInteger(); }
        try fields.finish();
        return .Ok(BasicConstraints(isAuthority: isAuthority, maximumDepth: depth));
    }
}

/// What a certificate's key may do (RFC 5280 §4.2.1.3).
@derive(Equatable)
public struct KeyUsage {
    /// Bit `i` is the standard's bit i.
    private let bits: Int64

    /// Sign messages, such as a TLS handshake.
    public var digitalSignature: Bool { self.has(0) }
    /// Sign content that the signer can't deny later.
    public var contentCommitment: Bool { self.has(1) }
    /// Encrypt keys, as RSA key exchange does.
    public var keyEncipherment: Bool { self.has(2) }
    /// Encrypt data directly.
    public var dataEncipherment: Bool { self.has(3) }
    /// Agree on keys (Diffie-Hellman).
    public var keyAgreement: Bool { self.has(4) }
    /// Sign certificates.
    public var certificateSigning: Bool { self.has(5) }
    /// Sign lists of revoked certificates.
    public var revocationListSigning: Bool { self.has(6) }

    /// Whether the key can take part in a TLS handshake: by signing it, or
    /// in older versions by receiving or agreeing on a key.
    var fitsHandshake: Bool { self.digitalSignature or self.keyEncipherment or self.keyAgreement }

    private func has(bit: Int64) -> Bool { (self.bits >> bit) & 1 == 1 }

    static func decoding(der: &Slice[UInt8]) -> KeyUsage throws CryptoError {
        var outer = DERReader(bytes: der);
        let contents = try outer.read(DERTag.bitString);
        try outer.finish();
        // The number of unused bits, then the bits, highest first.
        if contents.count < 2 or contents(0) > 7 { throw CryptoError.InvalidEncoding; }
        let unused: UInt8 = 0xff >> (8 - Int64(from: contents(0)));
        if contents(0) > 0 and contents(contents.count - 1) & unused != 0 { throw CryptoError.InvalidEncoding; }
        var bits: Int64 = 0;
        for i in 0..<16 {
            if i / 8 + 1 >= contents.count { break; }
            let bit = (contents(i / 8 + 1) >> (7 - i % 8)) & 1;
            bits = bits | (Int64(from: bit) << i);
        }
        return .Ok(KeyUsage(bits: bits));
    }
}

/// A use that a certificate can be limited to (RFC 5280 §4.2.1.12).
public struct KeyPurpose: Equatable, Hashable, Formattable {
    /// The identifier that stands for it.
    public let identifier: ObjectIdentifier

    /// A use that has no name here.
    public init(identifier identifier: ObjectIdentifier) { self.identifier = identifier; }

    /// A TLS server (id-kp-serverAuth).
    public static var serverAuthentication: KeyPurpose { KeyPurpose.numbered(1) }
    /// A TLS client (id-kp-clientAuth).
    public static var clientAuthentication: KeyPurpose { KeyPurpose.numbered(2) }
    /// Signed programs (id-kp-codeSigning).
    public static var codeSigning: KeyPurpose { KeyPurpose.numbered(3) }
    /// Signed and encrypted mail (id-kp-emailProtection).
    public static var emailProtection: KeyPurpose { KeyPurpose.numbered(4) }
    /// What a certificate says that is for every use (anyExtendedKeyUsage).
    /// Checking for this finds only such certificates, not all of them.
    public static var any: KeyPurpose { KeyPurpose(identifier: ObjectIdentifier(known: [0x55, 0x1d, 0x25, 0x00])) }

    /// `1.3.6.1.5.5.7.3.number`.
    static func numbered(number: UInt8) -> KeyPurpose {
        KeyPurpose(identifier: ObjectIdentifier(known: [0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, number]))
    }

    public func isEqual(to other: KeyPurpose) -> Bool { self.identifier == other.identifier }

    public func hash[H](mutating into hasher: H) where H: Hasher { self.identifier.hash(into: hasher); }

    /// Writes the dotted identifier.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        writer.pad(self.identifier.description(), options)
    }
}

/// Reads an ExtKeyUsageSyntax.
func decodedPurposes(der: &Slice[UInt8]) -> Array[KeyPurpose] throws CryptoError {
    var outer = DERReader(bytes: der);
    var fields = try outer.readSequence();
    try outer.finish();
    if fields.isAtEnd { throw CryptoError.InvalidEncoding; }
    var purposes: [KeyPurpose] = [];
    while not fields.isAtEnd { purposes.append(KeyPurpose(identifier: try readIdentifier(fields))); }
    return .Ok(purposes);
}

/// One name a certificate is for (RFC 5280 §4.2.1.6).
public enum AlternativeName {
    /// A host name, which may start with `*.`
    case DNS(String)
    /// An address.
    case IP(IpAddress)
    /// A mail address.
    case Email(String)
    /// A URI, such as a SPIFFE identity.
    case URI(String)
    /// A distinguished name.
    case Directory(DistinguishedName)
    /// Any other form: its DER tag and contents.
    case Other(tag: UInt8, contents: Array[UInt8])
}

extend AlternativeName: Equatable, Formattable {
    /// The same form with the same value. Host names are compared without
    /// regard to case.
    public func isEqual(to other: AlternativeName) -> Bool {
        match (self, other) {
            (.DNS(a), .DNS(b)) => a.lowercased() == b.lowercased(),
            (.IP(a), .IP(b)) => a == b,
            (.Email(a), .Email(b)) => a == b,
            (.URI(a), .URI(b)) => a == b,
            (.Directory(a), .Directory(b)) => a == b,
            (.Other(tag: a, contents: x), .Other(tag: b, contents: y)) => a == b and x == y,
            _ => false
        }
    }

    /// Writes the form and the value, such as `DNS:example.com`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        let text = match self {
            .DNS(host) => "DNS:\(host)",
            .IP(address) => "IP:\(address)",
            .Email(address) => "email:\(address)",
            .URI(uri) => "URI:\(uri)",
            .Directory(name) => "directory:\(name)",
            .Other(tag: tag, contents: contents) => "other(\(tag)):\(DigestOutput(bytes: contents).hexString)"
        };
        writer.pad(text, options)
    }
}

/// The DER tags of GeneralName's choices.
let emailNameTag: UInt8 = 0x81
let dnsNameTag: UInt8 = 0x82
let directoryNameTag: UInt8 = 0xa4
let uriNameTag: UInt8 = 0x86
let ipNameTag: UInt8 = 0x87

/// Reads a SubjectAltName.
func decodedNames(der: &Slice[UInt8]) -> Array[AlternativeName] throws CryptoError {
    var outer = DERReader(bytes: der);
    var fields = try outer.readSequence();
    try outer.finish();
    if fields.isAtEnd { throw CryptoError.InvalidEncoding; }
    var names: [AlternativeName] = [];
    while let some tag = fields.nextTag {
        let contents = try fields.read(tag);
        names.append(try decodedName(tag, contents));
    }
    return .Ok(names);
}

func decodedName(tag: UInt8, contents: Array[UInt8]) -> AlternativeName throws CryptoError {
    if tag == dnsNameTag { return .Ok(.DNS(try asciiText(contents))); }
    if tag == emailNameTag { return .Ok(.Email(try asciiText(contents))); }
    if tag == uriNameTag { return .Ok(.URI(try asciiText(contents))); }
    if tag == ipNameTag {
        guard let some address = ipAddress(contents) else { throw CryptoError.InvalidEncoding; }
        return .Ok(.IP(address));
    }
    if tag == directoryNameTag {
        var reader = DERReader(bytes: contents);
        let name = try DistinguishedName.reading(from: reader);
        try reader.finish();
        return .Ok(.Directory(name));
    }
    return .Ok(.Other(tag: tag, contents: contents));
}

/// An IA5String's contents. Printable characters only: a zero byte in a
/// name has been used to make it look like a shorter one.
func asciiText(contents: Array[UInt8]) -> String throws CryptoError {
    for c in contents {
        if c < 0x20 or c > 0x7e { throw CryptoError.InvalidEncoding; }
    }
    return .Ok(String(fromUtf8Unchecked: contents));
}

/// The address in 4 or 16 bytes.
func ipAddress(bytes: Array[UInt8]) -> IpAddress? {
    if bytes.count == 4 { return .Some(.V4(Ipv4Address(bytes(0), bytes(1), bytes(2), bytes(3)))); }
    if bytes.count != 16 { return null; }
    var high: UInt64 = 0;
    var low: UInt64 = 0;
    for i in 0..<8 {
        high = (high << 8) | UInt64(from: bytes(i));
        low = (low << 8) | UInt64(from: bytes(8 + i));
    }
    .Some(.V6(Ipv6Address(high: high, low: low, scopeId: 0)))
}

/// An address as 4 or 16 bytes, without the interface of a link-local one.
func addressBytes(address: IpAddress) -> Array[UInt8] {
    match address {
        .V4(v4) => v4.bits.toBytesBigEndian(),
        .V6(v6) => {
            var out: [UInt8] = [];
            for i in 0..<8 { out.append(contentsOf: v6.segment(i).toBytesBigEndian()); }
            out
        }
    }
}
