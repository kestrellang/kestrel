module x509

import crypto.der.(DERReader, DERRepresentable, DERTag)
import crypto.digest.(DigestOutput, SHA256)
import crypto.error.(CryptoError)
import crypto.key.(AnyPublicKey)
import crypto.pem.(PEMDocument)
import datetime.(DateTime, Instant, TimeZone)
import std.network.(IpAddress)

/// An X.509 certificate (RFC 5280): a public key, the names it belongs to,
/// and the signature of whoever vouches for that.
///
/// Reading a certificate checks its form and nothing else. Anyone can make
/// one with any names in it, so check it with a `TrustStore` before
/// believing what it says.
///
/// # Examples
///
/// ```
/// let certificate = try Certificate(pemRepresentation: text);
/// println("\(certificate.subject) until \(certificate.notAfter)");
/// for name in certificate.dnsNames { println(name); }
/// ```
public struct Certificate: DERRepresentable, Equatable, Hashable {
    private var encoded: Array[UInt8]
    private var fields: CertificateFields

    /// `"CERTIFICATE"`.
    public static var pemLabel: String { "CERTIFICATE" }

    /// Reads a certificate. Throws `.InvalidEncoding` if it is malformed,
    /// has an extension twice, or has one of the extensions that this
    /// package understands in a form that it doesn't.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = CertificateFields.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(fields) = decoded else { throw CryptoError.InvalidEncoding; }
        self.encoded = der.toOwned();
        self.fields = fields;
    }

    /// Reads every certificate in PEM text, such as a server's chain file or
    /// a bundle of authorities. Blocks of other kinds are skipped, so text
    /// without any certificates gives an empty array.
    public static func all(in pem: String) -> Array[Certificate] throws CryptoError {
        var certificates: [Certificate] = [];
        for document in try PEMDocument.all(in: pem) {
            if document.label != Certificate.pemLabel { continue; }
            certificates.append(try Certificate(pemDocument: document));
        }
        return .Ok(certificates);
    }

    /// The certificate as DER, exactly as it was read.
    public var derRepresentation: Array[UInt8] { self.encoded }

    /// SHA-256 of the whole certificate, which identifies it. A renewed
    /// certificate has another one; see `publicKeyFingerprint`.
    public var fingerprint: DigestOutput { SHA256.hash(self.encoded) }

    /// 1, or 3 for a certificate with extensions, as all current ones are.
    public var version: Int64 { self.fields.version }

    /// The number the issuer gave it, as the big-endian bytes stored.
    public var serialNumber: Array[UInt8] { self.fields.serialNumber }

    /// Who it is about.
    public var subject: DistinguishedName { self.fields.subject }

    /// Who issued it.
    public var issuer: DistinguishedName { self.fields.issuer }

    /// The first moment it is valid.
    public var notBefore: Instant { self.fields.notBefore }

    /// The last second it is valid.
    public var notAfter: Instant { self.fields.notAfter }

    /// The key it vouches for. Throws for a key that `AnyPublicKey` doesn't
    /// support.
    public var publicKey: AnyPublicKey throws CryptoError { AnyPublicKey(derRepresentation: self.fields.publicKey) }

    /// The key and its algorithm as they stand in the certificate, a
    /// SubjectPublicKeyInfo in DER. Also there for keys that `publicKey`
    /// doesn't support.
    public var publicKeyInfo: Array[UInt8] { self.fields.publicKey }

    /// SHA-256 of `publicKeyInfo`. It stays the same when a certificate is
    /// renewed for the same key.
    public var publicKeyFingerprint: DigestOutput { SHA256.hash(self.fields.publicKey) }

    /// How it was signed, or null for an algorithm that isn't supported.
    public var signatureAlgorithm: SignatureAlgorithm? { SignatureAlgorithm.named(self.fields.algorithm) }

    /// Every name it is for.
    public var alternativeNames: Array[AlternativeName] { self.fields.names }

    /// The hosts it is for. One that starts with `*.` stands for any one
    /// label there.
    public var dnsNames: Array[String] {
        var out: [String] = [];
        for name in self.fields.names {
            if let .DNS(host) = name { out.append(host); }
        }
        out
    }

    /// The addresses it is for.
    public var ipAddresses: Array[IpAddress] {
        var out: [IpAddress] = [];
        for name in self.fields.names {
            if let .IP(address) = name { out.append(address); }
        }
        out
    }

    /// The mail addresses it is for.
    public var emailAddresses: Array[String] {
        var out: [String] = [];
        for name in self.fields.names {
            if let .Email(address) = name { out.append(address); }
        }
        out
    }

    /// The URIs it is for, such as a service's SPIFFE identity.
    public var uris: Array[String] {
        var out: [String] = [];
        for name in self.fields.names {
            if let .URI(uri) = name { out.append(uri); }
        }
        out
    }

    /// Whether and how far it may issue others, if it says.
    public var basicConstraints: BasicConstraints? { self.fields.basicConstraints }

    /// Whether it belongs to an authority.
    public var isAuthority: Bool { self.fields.basicConstraints.map { it.isAuthority } ?? false }

    /// What its key may do, if it says.
    public var keyUsage: KeyUsage? { self.fields.keyUsage }

    /// What it may be used for, if it says.
    public var purposes: Array[KeyPurpose]? { self.fields.purposes }

    /// Every extension, including the ones with a property of their own.
    public var extensions: Array[CertificateExtension] { self.fields.extensions }

    /// Whether the subject and the issuer are the same, as for the
    /// certificate at the top of a chain.
    public var isSelfIssued: Bool { self.fields.subject == self.fields.issuer }

    /// Whether `time` is within its validity.
    public func isValid(at time: Instant) -> Bool { self.validity(at: time) == null }

    /// Whether it is for `host`, a name or an address. This is only one of
    /// the checks that `TrustStore.verifyServer` does.
    public func matches(host host: String) -> Bool {
        guard let some server = ServerName.parsing(host) else { return false; }
        for name in self.fields.names {
            if server.matches(name) { return true; }
        }
        false
    }

    /// Whether `issuer`'s key made the signature. This is only one of the
    /// checks that `TrustStore` does.
    public func isSigned(by issuer: Certificate) -> Bool { self.signature(by: issuer) == null }

    public func isEqual(to other: Certificate) -> Bool { self.encoded == other.encoded }

    public func hash[H](mutating into hasher: H) where H: Hasher { hasher.write(self.encoded.asSlice()); }

    // --- for TrustStore ---

    var nameConstraints: NameConstraints? { self.fields.nameConstraints }

    /// What is wrong with the validity at `time`, if anything.
    func validity(at time: Instant) -> CertificateProblem? {
        if time < self.fields.notBefore { return .NotYetValid; }
        // `notAfter` includes the whole second it names.
        if time.secondsSinceEpoch > self.fields.notAfter.secondsSinceEpoch { return .Expired; }
        null
    }

    /// What is wrong with the signature if `issuer` made it, if anything.
    func signature(by issuer: Certificate) -> CertificateProblem? {
        guard let some algorithm = self.signatureAlgorithm else { return .UnsupportedAlgorithm; }
        guard let .Ok(key) = issuer.publicKey else { return .UnsupportedAlgorithm; }
        // Larger keys than any authority has only serve to waste time.
        if let .RSA(rsa) = key, rsa.bitCount > 8192 or rsa.exponent.count > 4 { return .UnsupportedAlgorithm; }
        if algorithm.isValid(self.fields.signature, for: self.fields.signedPart, by: key) { return null; }
        .InvalidSignature
    }

    /// Whether it may be used for `purpose`: it says so, or doesn't say.
    func allows(purpose: KeyPurpose) -> Bool {
        guard let some purposes = self.fields.purposes else { return true; }
        purposes.contains(purpose) or purposes.contains(KeyPurpose.any)
    }

    /// Whether it has a critical extension that isn't checked here.
    var hasUnknownCriticalExtension: Bool {
        for item in self.fields.extensions {
            if item.isCritical and not item.isUnderstood { return true; }
        }
        false
    }
}

/// One extension of a certificate (RFC 5280 §4.2).
public struct CertificateExtension {
    /// What it is.
    public let identifier: ObjectIdentifier
    /// Whether a certificate must be refused by whoever doesn't know it.
    public let isCritical: Bool
    /// Its contents, DER for all the standard ones.
    public let value: Array[UInt8]

    var isUnderstood: Bool {
        for number in [15, 17, 19, 30, 37] {
            if self.identifier == standardExtension(UInt8(truncating: number)) { return true; }
        }
        false
    }
}

/// A certificate's contents.
struct CertificateFields {
    /// The TBSCertificate, the part that is signed, as DER.
    var signedPart: Array[UInt8]
    /// The AlgorithmIdentifier of the signature, as DER.
    var algorithm: Array[UInt8]
    var signature: Array[UInt8]

    var version: Int64
    var serialNumber: Array[UInt8]
    var issuer: DistinguishedName
    var notBefore: Instant
    var notAfter: Instant
    var subject: DistinguishedName
    /// The SubjectPublicKeyInfo, as DER.
    var publicKey: Array[UInt8]

    var extensions: Array[CertificateExtension] = []
    var identifiers: Set[ObjectIdentifier] = Set[ObjectIdentifier]()
    var names: Array[AlternativeName] = []
    var basicConstraints: BasicConstraints? = null
    var keyUsage: KeyUsage? = null
    var purposes: Array[KeyPurpose]? = null
    var nameConstraints: NameConstraints? = null

    static func decoding(der: &Slice[UInt8]) -> CertificateFields throws CryptoError {
        var outer = DERReader(bytes: der);
        var parts = try outer.readSequence();
        try outer.finish();
        let signedPart = try parts.readRawElement();
        let algorithm = try parts.readRawElement();
        let signature = try parts.readBitString();
        try parts.finish();

        var whole = DERReader(bytes: signedPart);
        var tbs = try whole.readSequence();
        var version: Int64 = 1;
        if tbs.nextTag == DERTag.context(0) {
            var explicit = try tbs.readContext(0);
            version = try explicit.readSmallInteger() + 1;
            try explicit.finish();
        }
        if version > 3 { throw CryptoError.InvalidEncoding; }
        // Not always positive or short, whatever the standard says.
        let serialNumber = try tbs.read(DERTag.integer);
        if serialNumber.isEmpty { throw CryptoError.InvalidEncoding; }
        // Named twice, once under the signature. They have to agree.
        if try tbs.readRawElement() != algorithm { throw CryptoError.InvalidEncoding; }
        let issuer = try DistinguishedName.reading(from: tbs);
        var validity = try tbs.readSequence();
        let notBefore = try readTime(validity);
        let notAfter = try readTime(validity);
        try validity.finish();
        let subject = try DistinguishedName.reading(from: tbs);
        if tbs.nextTag != DERTag.sequence { throw CryptoError.InvalidEncoding; }
        let publicKey = try tbs.readRawElement();
        // Unique identifiers, which nothing uses.
        for number in [1, 2] {
            let tag = DERTag.primitiveContext(UInt8(truncating: number));
            if version > 1 and tbs.nextTag == tag { let _ = try tbs.read(tag); }
        }

        var fields = CertificateFields(
            signedPart: signedPart, algorithm: algorithm, signature: signature,
            version: version, serialNumber: serialNumber, issuer: issuer,
            notBefore: notBefore, notAfter: notAfter, subject: subject, publicKey: publicKey
        );
        if version == 3 and not tbs.isAtEnd {
            var explicit = try tbs.readContext(3);
            var list = try explicit.readSequence();
            try explicit.finish();
            if list.isAtEnd { throw CryptoError.InvalidEncoding; }
            while not list.isAtEnd { try fields.add(try readExtension(list)); }
        }
        try tbs.finish();
        return .Ok(fields);
    }

    /// Takes in one extension. A second one of the same kind is malformed.
    mutating func add(item: CertificateExtension) -> () throws CryptoError {
        if not self.identifiers.insert(item.identifier) { throw CryptoError.InvalidEncoding; }
        let name = item.identifier;
        if name == standardExtension(15) { self.keyUsage = .Some(try KeyUsage.decoding(item.value)); }
        if name == standardExtension(17) { self.names = try decodedNames(item.value); }
        if name == standardExtension(19) { self.basicConstraints = .Some(try BasicConstraints.decoding(item.value)); }
        if name == standardExtension(30) { self.nameConstraints = .Some(try NameConstraints.decoding(item.value)); }
        if name == standardExtension(37) { self.purposes = .Some(try decodedPurposes(item.value)); }
        self.extensions.append(item);
        return .Ok(());
    }
}

func readExtension(mutating list: DERReader) -> CertificateExtension throws CryptoError {
    var fields = try list.readSequence();
    let identifier = try readIdentifier(fields);
    var isCritical = false;
    if fields.nextTag == DERTag.boolean { isCritical = try fields.readBoolean(); }
    let value = try fields.readOctetString();
    try fields.finish();
    return .Ok(CertificateExtension(identifier: identifier, isCritical: isCritical, value: value));
}

/// Reads a UTCTime (`YYMMDDhhmmssZ`) or a GeneralizedTime
/// (`YYYYMMDDhhmmssZ`), in the only forms allowed here (RFC 5280 §4.1.2.5).
func readTime(mutating reader: DERReader) -> Instant throws CryptoError {
    let isShort = reader.nextTag == DERTag.utcTime;
    let text = try reader.read(if isShort { DERTag.utcTime } else { DERTag.generalizedTime });
    let yearDigits = if isShort { 2 } else { 4 };
    if text.count != yearDigits + 11 or text(text.count - 1) != 0x5a { throw CryptoError.InvalidEncoding; }
    for c in text(0..<(text.count - 1)) {
        if c < 0x30 or c > 0x39 { throw CryptoError.InvalidEncoding; }
    }
    var year = decimalValue(text(0..<yearDigits));
    // Two digits stand for 1950 to 2049.
    if isShort { year += if year < 50 { 2000 } else { 1900 }; }
    let rest = text(yearDigits..).toOwned();
    let parsed = DateTime(
        year: year, month: decimalValue(rest(0..<2)), day: decimalValue(rest(2..<4)),
        hour: decimalValue(rest(4..<6)), minute: decimalValue(rest(6..<8)), second: decimalValue(rest(8..<10))
    );
    guard let .Ok(time) = parsed else { throw CryptoError.InvalidEncoding; }
    return .Ok(time.toInstant(in: TimeZone.utc));
}

func decimalValue(digits: &Slice[UInt8]) -> Int64 {
    var value = 0;
    for c in digits { value = value * 10 + Int64(from: c - 0x30); }
    value
}
