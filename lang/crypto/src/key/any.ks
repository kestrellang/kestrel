module crypto.key

import crypto.curve25519.(Ed25519PrivateKey, Ed25519PublicKey, X25519PrivateKey, X25519PublicKey, ed25519OID, x25519OID)
import crypto.der.(DERReader, DERRepresentable, PrivateKeyRepresentable, KeyEnvelope, bytesEqual, unexpectedLabel)
import crypto.ec.(ECPrivateKey, ECPublicKey, ecPublicKeyOID)
import crypto.error.(CryptoError)
import crypto.kem.(XWingPrivateKey, XWingPublicKey, xwingOID)
import crypto.mldsa.(MLDSAPrivateKey, MLDSAPublicKey)
import crypto.mlkem.(MLKEMPrivateKey, MLKEMPublicKey)
import crypto.pem.(PEMDocument)
import crypto.rsa.(RSAPrivateKey, RSAPublicKey, rsaEncryptionOID)

// Loading a key whose type isn't known until it has been read, such as a
// key file named in a configuration. When the type is known, load it as
// that type: a key of another type is then an error instead of a case to
// handle.
//
// Which signature scheme a key is for is not part of the file, so these
// hold plain keys, to be bound to a scheme by the caller.

/// A public key of any type this package supports, told apart by the
/// algorithm named inside it.
///
/// # Examples
///
/// ```
/// match try AnyPublicKey(pemRepresentation: text) {
///     .Ed25519(key) => check(key),
///     .P256(key) => check(ECDSAVerifyingKey[P256, SHA256](key: key)),
///     .RSA(key) => check(RSAPSSVerifyingKey[SHA256](key: key)),
///     _ => reject()
/// }
/// ```
public enum AnyPublicKey: DERRepresentable, Equatable, Hashable {
    case RSA(RSAPublicKey)
    case P256(ECPublicKey[crypto.ec.P256])
    case P384(ECPublicKey[crypto.ec.P384])
    case P521(ECPublicKey[crypto.ec.P521])
    case Ed25519(Ed25519PublicKey)
    case X25519(X25519PublicKey)
    case MLKEM768(MLKEMPublicKey[crypto.mlkem.MLKEM768])
    case MLKEM1024(MLKEMPublicKey[crypto.mlkem.MLKEM1024])
    case XWing(XWingPublicKey)
    case MLDSA44(MLDSAPublicKey[crypto.mldsa.MLDSA44])
    case MLDSA65(MLDSAPublicKey[crypto.mldsa.MLDSA65])
    case MLDSA87(MLDSAPublicKey[crypto.mldsa.MLDSA87])

    /// `"PUBLIC KEY"` (X.509 SubjectPublicKeyInfo).
    public static var pemLabel: String { "PUBLIC KEY" }

    /// Decodes a SubjectPublicKeyInfo key of any supported type. Throws
    /// `.UnsupportedAlgorithm` for others.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        let decoded = decodedPublicKey(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self = key;
    }

    /// Accepts `PUBLIC KEY` and the older `RSA PUBLIC KEY` (PKCS #1).
    public init(pemDocument document: PEMDocument) throws CryptoError {
        var decoded: AnyPublicKey throws CryptoError = .Err(unexpectedLabel(document.label, "PUBLIC KEY"));
        if document.label == "PUBLIC KEY" { decoded = decodedPublicKey(document.bytes); }
        if document.label == "RSA PUBLIC KEY" { decoded = RSAPublicKey(pemDocument: document).map { .RSA(it) }; }
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self = key;
    }

    /// The key as SubjectPublicKeyInfo DER.
    public var derRepresentation: Array[UInt8] {
        match self {
            .RSA(key) => key.derRepresentation,
            .P256(key) => key.derRepresentation,
            .P384(key) => key.derRepresentation,
            .P521(key) => key.derRepresentation,
            .Ed25519(key) => key.derRepresentation,
            .X25519(key) => key.derRepresentation,
            .MLKEM768(key) => key.derRepresentation,
            .MLKEM1024(key) => key.derRepresentation,
            .XWing(key) => key.derRepresentation,
            .MLDSA44(key) => key.derRepresentation,
            .MLDSA65(key) => key.derRepresentation,
            .MLDSA87(key) => key.derRepresentation
        }
    }
}

extend AnyPublicKey {
    /// The same kind of key with the same value. A key's DER names both.
    public func isEqual(to other: AnyPublicKey) -> Bool { bytesEqual(self.derRepresentation, other.derRepresentation) }

    public func hash[H](mutating into hasher: H) where H: Hasher { hasher.write(self.derRepresentation.asSlice()); }
}

/// A private key of any type this package supports, told apart by the
/// algorithm named inside it. See `AnyPublicKey`.
///
/// # Examples
///
/// ```
/// let key = try AnyPrivateKey(pemRepresentation: text, password: password);
/// let publicPEM = key.publicKey.pemRepresentation;
/// ```
public enum AnyPrivateKey: PrivateKeyRepresentable {
    case RSA(RSAPrivateKey)
    case P256(ECPrivateKey[crypto.ec.P256])
    case P384(ECPrivateKey[crypto.ec.P384])
    case P521(ECPrivateKey[crypto.ec.P521])
    case Ed25519(Ed25519PrivateKey)
    case X25519(X25519PrivateKey)
    case MLKEM768(MLKEMPrivateKey[crypto.mlkem.MLKEM768])
    case MLKEM1024(MLKEMPrivateKey[crypto.mlkem.MLKEM1024])
    case XWing(XWingPrivateKey)
    case MLDSA44(MLDSAPrivateKey[crypto.mldsa.MLDSA44])
    case MLDSA65(MLDSAPrivateKey[crypto.mldsa.MLDSA65])
    case MLDSA87(MLDSAPrivateKey[crypto.mldsa.MLDSA87])

    /// `"PRIVATE KEY"` (PKCS #8).
    public static var pemLabel: String { "PRIVATE KEY" }

    /// Decodes a PKCS #8 key of any supported type. Throws
    /// `.UnsupportedAlgorithm` for others.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        let decoded = decodedPrivateKey(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self = key;
    }

    /// Accepts `PRIVATE KEY` (PKCS #8) and the older `RSA PRIVATE KEY`
    /// (PKCS #1) and `EC PRIVATE KEY` (SEC 1).
    public init(pemDocument document: PEMDocument) throws CryptoError {
        var decoded: AnyPrivateKey throws CryptoError = .Err(unexpectedLabel(document.label, "PRIVATE KEY"));
        if document.label == "PRIVATE KEY" { decoded = decodedPrivateKey(document.bytes); }
        if document.label == "RSA PRIVATE KEY" { decoded = RSAPrivateKey(pemDocument: document).map { .RSA(it) }; }
        if document.label == "EC PRIVATE KEY" { decoded = AnyPrivateKey.decodingSEC1(document); }
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self = key;
    }

    /// A SEC 1 block names its curve in an optional field. The scalar's
    /// length tells the curves apart just as well, and is always there.
    static func decodingSEC1(document: PEMDocument) -> AnyPrivateKey throws CryptoError {
        var outer = DERReader(bytes: document.bytes);
        var fields = try outer.readSequence();
        let _ = try fields.readSmallInteger();
        let scalar = try fields.readOctetString();
        match scalar.count {
            32 => .Ok(.P256(try ECPrivateKey[crypto.ec.P256](pemDocument: document))),
            48 => .Ok(.P384(try ECPrivateKey[crypto.ec.P384](pemDocument: document))),
            66 => .Ok(.P521(try ECPrivateKey[crypto.ec.P521](pemDocument: document))),
            _ => .Err(CryptoError.UnsupportedAlgorithm)
        }
    }

    /// The matching public key.
    public var publicKey: AnyPublicKey {
        match self {
            .RSA(key) => .RSA(key.publicKey),
            .P256(key) => .P256(key.publicKey),
            .P384(key) => .P384(key.publicKey),
            .P521(key) => .P521(key.publicKey),
            .Ed25519(key) => .Ed25519(key.publicKey),
            .X25519(key) => .X25519(key.publicKey),
            .MLKEM768(key) => .MLKEM768(key.publicKey),
            .MLKEM1024(key) => .MLKEM1024(key.publicKey),
            .XWing(key) => .XWing(key.publicKey),
            .MLDSA44(key) => .MLDSA44(key.publicKey),
            .MLDSA65(key) => .MLDSA65(key.publicKey),
            .MLDSA87(key) => .MLDSA87(key.publicKey)
        }
    }

    /// The key as PKCS #8 DER.
    public var derRepresentation: Array[UInt8] {
        match self {
            .RSA(key) => key.derRepresentation,
            .P256(key) => key.derRepresentation,
            .P384(key) => key.derRepresentation,
            .P521(key) => key.derRepresentation,
            .Ed25519(key) => key.derRepresentation,
            .X25519(key) => key.derRepresentation,
            .MLKEM768(key) => key.derRepresentation,
            .MLKEM1024(key) => key.derRepresentation,
            .XWing(key) => key.derRepresentation,
            .MLDSA44(key) => key.derRepresentation,
            .MLDSA65(key) => key.derRepresentation,
            .MLDSA87(key) => key.derRepresentation
        }
    }
}

/// The algorithms an AlgorithmIdentifier can name, curve included.
enum KeyKind {
    case RSA
    case P256
    case P384
    case P521
    case Ed25519
    case X25519
    case MLKEM768
    case MLKEM1024
    case XWing
    case MLDSA44
    case MLDSA65
    case MLDSA87

    /// Reads the algorithm, and for id-ecPublicKey the curve after it.
    static func named(mutating algorithm: DERReader) -> KeyKind throws CryptoError {
        let oid = try algorithm.readObjectIdentifier();
        if bytesEqual(oid, rsaEncryptionOID()) { return .Ok(.RSA); }
        if bytesEqual(oid, ed25519OID()) { return .Ok(.Ed25519); }
        if bytesEqual(oid, x25519OID()) { return .Ok(.X25519); }
        if bytesEqual(oid, crypto.mlkem.MLKEM768.objectIdentifier) { return .Ok(.MLKEM768); }
        if bytesEqual(oid, crypto.mlkem.MLKEM1024.objectIdentifier) { return .Ok(.MLKEM1024); }
        if bytesEqual(oid, xwingOID()) { return .Ok(.XWing); }
        if bytesEqual(oid, crypto.mldsa.MLDSA44.objectIdentifier) { return .Ok(.MLDSA44); }
        if bytesEqual(oid, crypto.mldsa.MLDSA65.objectIdentifier) { return .Ok(.MLDSA65); }
        if bytesEqual(oid, crypto.mldsa.MLDSA87.objectIdentifier) { return .Ok(.MLDSA87); }
        if not bytesEqual(oid, ecPublicKeyOID()) { throw CryptoError.UnsupportedAlgorithm; }
        let curve = try algorithm.readObjectIdentifier();
        if bytesEqual(curve, crypto.ec.P256.objectIdentifier) { return .Ok(.P256); }
        if bytesEqual(curve, crypto.ec.P384.objectIdentifier) { return .Ok(.P384); }
        if bytesEqual(curve, crypto.ec.P521.objectIdentifier) { return .Ok(.P521); }
        throw CryptoError.UnsupportedAlgorithm;
    }
}

// These are outside the enums because inside one, `.RSA` in a pattern over
// `KeyKind` would be taken for the enclosing enum's own case.

func decodedPublicKey(der: &Slice[UInt8]) -> AnyPublicKey throws CryptoError {
    var (algorithm, _) = try KeyEnvelope.readPublicKeyInfo(der);
    let kind = try KeyKind.named(algorithm);
    match kind {
        .RSA => .Ok(.RSA(try RSAPublicKey(derRepresentation: der))),
        .P256 => .Ok(.P256(try ECPublicKey[crypto.ec.P256](derRepresentation: der))),
        .P384 => .Ok(.P384(try ECPublicKey[crypto.ec.P384](derRepresentation: der))),
        .P521 => .Ok(.P521(try ECPublicKey[crypto.ec.P521](derRepresentation: der))),
        .Ed25519 => .Ok(.Ed25519(try Ed25519PublicKey(derRepresentation: der))),
        .X25519 => .Ok(.X25519(try X25519PublicKey(derRepresentation: der))),
        .MLKEM768 => .Ok(.MLKEM768(try MLKEMPublicKey[crypto.mlkem.MLKEM768](derRepresentation: der))),
        .MLKEM1024 => .Ok(.MLKEM1024(try MLKEMPublicKey[crypto.mlkem.MLKEM1024](derRepresentation: der))),
        .XWing => .Ok(.XWing(try XWingPublicKey(derRepresentation: der))),
        .MLDSA44 => .Ok(.MLDSA44(try MLDSAPublicKey[crypto.mldsa.MLDSA44](derRepresentation: der))),
        .MLDSA65 => .Ok(.MLDSA65(try MLDSAPublicKey[crypto.mldsa.MLDSA65](derRepresentation: der))),
        .MLDSA87 => .Ok(.MLDSA87(try MLDSAPublicKey[crypto.mldsa.MLDSA87](derRepresentation: der)))
    }
}

func decodedPrivateKey(der: &Slice[UInt8]) -> AnyPrivateKey throws CryptoError {
    var (algorithm, _) = try KeyEnvelope.readPrivateKeyInfo(der);
    let kind = try KeyKind.named(algorithm);
    match kind {
        .RSA => .Ok(.RSA(try RSAPrivateKey(derRepresentation: der))),
        .P256 => .Ok(.P256(try ECPrivateKey[crypto.ec.P256](derRepresentation: der))),
        .P384 => .Ok(.P384(try ECPrivateKey[crypto.ec.P384](derRepresentation: der))),
        .P521 => .Ok(.P521(try ECPrivateKey[crypto.ec.P521](derRepresentation: der))),
        .Ed25519 => .Ok(.Ed25519(try Ed25519PrivateKey(derRepresentation: der))),
        .X25519 => .Ok(.X25519(try X25519PrivateKey(derRepresentation: der))),
        .MLKEM768 => .Ok(.MLKEM768(try MLKEMPrivateKey[crypto.mlkem.MLKEM768](derRepresentation: der))),
        .MLKEM1024 => .Ok(.MLKEM1024(try MLKEMPrivateKey[crypto.mlkem.MLKEM1024](derRepresentation: der))),
        .XWing => .Ok(.XWing(try XWingPrivateKey(derRepresentation: der))),
        .MLDSA44 => .Ok(.MLDSA44(try MLDSAPrivateKey[crypto.mldsa.MLDSA44](derRepresentation: der))),
        .MLDSA65 => .Ok(.MLDSA65(try MLDSAPrivateKey[crypto.mldsa.MLDSA65](derRepresentation: der))),
        .MLDSA87 => .Ok(.MLDSA87(try MLDSAPrivateKey[crypto.mldsa.MLDSA87](derRepresentation: der)))
    }
}
