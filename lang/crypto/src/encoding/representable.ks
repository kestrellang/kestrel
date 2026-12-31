module crypto.der

import crypto.error.(CryptoError)
import crypto.pem.(PEMDocument)

/// A key that can be stored as DER and as PEM text.
///
/// Public keys use the X.509 `SubjectPublicKeyInfo` structure (PEM label
/// `PUBLIC KEY`); private keys use PKCS #8 (`PRIVATE KEY`). Both name
/// their algorithm inside, so loading a key as the wrong type throws
/// `.UnsupportedAlgorithm` instead of misreading it.
///
/// A conforming type declares `pemLabel`, `init(derRepresentation:)` and
/// `derRepresentation`; the PEM members are defined once here. A type
/// that also reads an older format (such as `RSA PUBLIC KEY`) declares
/// its own `init(pemDocument:)`.
///
/// # Examples
///
/// ```
/// let key = try Ed25519PublicKey(pemRepresentation: File.readText("key.pem").expect("read"));
/// let text = key.pemRepresentation;
/// ```
public protocol DERRepresentable {
    /// The PEM label this type writes, such as `"PUBLIC KEY"`.
    static var pemLabel: String { get }

    /// Decodes a key from DER. Throws `.InvalidEncoding` for malformed
    /// DER, `.UnsupportedAlgorithm` for another algorithm's key, and
    /// `.InvalidKey` for a key that is well-formed but not usable.
    init(derRepresentation der: &Slice[UInt8]) throws CryptoError

    /// The key as DER.
    var derRepresentation: Array[UInt8] { get }

    /// Decodes a key from a parsed PEM block. The default accepts only
    /// `pemLabel` and throws `.UnexpectedPEMLabel` for any other, or
    /// `.PasswordRequired` for an encrypted private key.
    init(pemDocument document: PEMDocument) throws CryptoError
}

extend DERRepresentable {
    public init(pemDocument document: PEMDocument) throws CryptoError {
        if document.label != Self.pemLabel { throw unexpectedLabel(document.label, Self.pemLabel); }
        var failure = CryptoError.InvalidEncoding;
        var decoded: Self? = null;
        match Self(derRepresentation: document.bytes) {
            .Ok(key) => { decoded = key; },
            .Err(error) => { failure = error; }
        };
        guard let some key = decoded else { throw failure; }
        self = key;
    }

    /// Decodes a key from PEM text holding exactly one block.
    public init(pemRepresentation text: String) throws CryptoError {
        var failure = CryptoError.InvalidEncoding;
        var decoded: Self? = null;
        match PEMDocument(parsing: text) {
            .Ok(document) => match Self(pemDocument: document) {
                .Ok(key) => { decoded = key; },
                .Err(error) => { failure = error; }
            },
            .Err(error) => { failure = error; }
        };
        guard let some key = decoded else { throw failure; }
        self = key;
    }

    /// The key as PEM text.
    public var pemRepresentation: String {
        PEMDocument(label: Self.pemLabel, bytes: self.derRepresentation).text
    }
}

/// The error for a PEM block labelled `found` where `expected` was
/// wanted. An encrypted private key gets its own, so the caller knows to
/// ask for the password.
func unexpectedLabel(found: String, expected: String) -> CryptoError {
    if expected == "PRIVATE KEY" and found == encryptedPrivateKeyLabel { return CryptoError.PasswordRequired; }
    CryptoError.UnexpectedPEMLabel
}

/// `[0] IMPLICIT`, the tag of a seed in a post-quantum private key.
let seedTag: UInt8 = 0x80

/// DER shapes shared by every key type: the two envelopes that wrap an
/// algorithm identifier around key bytes.
struct KeyEnvelope {
    /// `SubjectPublicKeyInfo` (RFC 5280 §4.1): the `algorithm` element
    /// (a whole AlgorithmIdentifier SEQUENCE) and the key as a BIT STRING.
    static func publicKeyInfo(algorithm: &Slice[UInt8], key: &Slice[UInt8]) -> Array[UInt8] {
        var fields: [UInt8] = [];
        fields.append(contentsOf: algorithm);
        fields.append(contentsOf: DER.bitString(key));
        DER.sequence(fields)
    }

    /// Splits a `SubjectPublicKeyInfo` into a reader over the
    /// AlgorithmIdentifier's fields and the key bytes.
    static func readPublicKeyInfo(der: &Slice[UInt8]) -> (DERReader, Array[UInt8]) throws CryptoError {
        var outer = DERReader(bytes: der);
        var info = try outer.readSequence();
        try outer.finish();
        let algorithm = try info.readSequence();
        let key = try info.readBitString();
        try info.finish();
        return .Ok((algorithm, key));
    }

    /// PKCS #8 `PrivateKeyInfo` (RFC 5208 §5), version 0: the `algorithm`
    /// element and the key wrapped in an OCTET STRING.
    static func privateKeyInfo(algorithm: &Slice[UInt8], key: &Slice[UInt8]) -> Array[UInt8] {
        var fields: [UInt8] = DER.unsignedInteger(Array[UInt8](repeating: 0, count: 1));
        fields.append(contentsOf: algorithm);
        fields.append(contentsOf: DER.octetString(key));
        DER.sequence(fields)
    }

    /// Splits a PKCS #8 `PrivateKeyInfo` into a reader over the
    /// AlgorithmIdentifier's fields and the wrapped key bytes. Version 0
    /// and version 1 (RFC 5958, which may append attributes and the
    /// public key) are both accepted; the trailing optional fields are
    /// not interpreted.
    static func readPrivateKeyInfo(der: &Slice[UInt8]) -> (DERReader, Array[UInt8]) throws CryptoError {
        var outer = DERReader(bytes: der);
        var info = try outer.readSequence();
        try outer.finish();
        let version = try info.readSmallInteger();
        if version > 1 { throw CryptoError.InvalidEncoding; }
        let algorithm = try info.readSequence();
        let key = try info.readOctetString();
        while not info.isAtEnd { let _ = try info.readRawElement(); }
        return .Ok((algorithm, key));
    }

    /// An AlgorithmIdentifier that is just an OID with no parameters, as
    /// the Curve25519 algorithms use (RFC 8410 §3).
    static func bareAlgorithm(oid: &Slice[UInt8]) -> Array[UInt8] {
        DER.sequence(DER.objectIdentifier(oid))
    }

    /// Checks that `algorithm` is exactly `oid` with no parameters.
    /// Throws `.UnsupportedAlgorithm` for any other OID.
    static func expectBareAlgorithm(mutating algorithm: DERReader, oid: &Slice[UInt8]) -> () throws CryptoError {
        let found = try algorithm.readObjectIdentifier();
        if not bytesEqual(found, oid) { throw CryptoError.UnsupportedAlgorithm; }
        try algorithm.finish();
        return .Ok(());
    }

    /// The key inside a post-quantum PKCS #8 envelope (RFC 9935 §6, RFC
    /// 9881 §6): the seed, or the seed with the expanded key it makes.
    /// Returns the seed, and the expanded key if there is one, to be
    /// checked against it. Throws `.UnsupportedAlgorithm` for the form that
    /// has only the expanded key.
    static func readSeed(wrapped: &Slice[UInt8]) -> (Array[UInt8], Array[UInt8]?) throws CryptoError {
        var inner = DERReader(bytes: wrapped);
        if inner.nextTag == DERTag.octetString { throw CryptoError.UnsupportedAlgorithm; }
        if inner.nextTag == DERTag.sequence {
            var both = try inner.readSequence();
            try inner.finish();
            let seed = try both.readOctetString();
            let expanded = try both.readOctetString();
            try both.finish();
            return .Ok((seed, .Some(expanded)));
        }
        let seed = try inner.read(seedTag);
        try inner.finish();
        return .Ok((seed, null));
    }

    /// The seed as `readSeed` reads it.
    static func seedElement(seed: &Slice[UInt8]) -> Array[UInt8] { DER.element(seedTag, seed) }
}

/// Plain equality of public byte strings such as OIDs. Not constant-time.
func bytesEqual(a: &Slice[UInt8], b: &Slice[UInt8]) -> Bool {
    if a.count != b.count { return false; }
    for i in 0..<a.count {
        if a(i) != b(i) { return false; }
    }
    true
}
