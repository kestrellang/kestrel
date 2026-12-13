module crypto.p256

import crypto.agreement.(KeyAgreementKey, SharedSecret)
import crypto.bytes.(ByteValue)
import crypto.der.(DERRepresentable, DERReader, DERTag, DER, KeyEnvelope, bytesEqual)
import crypto.error.(CryptoError)
import crypto.pem.(PEMDocument)
import crypto.random.(randomBytes)

/// The id-ecPublicKey OID 1.2.840.10045.2.1 (RFC 5480), DER-encoded.
func ecPublicKeyOID() -> Array[UInt8] { [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01] }

/// The prime256v1 (P-256) OID 1.2.840.10045.3.1.7, DER-encoded.
func p256OID() -> Array[UInt8] { [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07] }

/// The AlgorithmIdentifier both key envelopes carry: id-ecPublicKey with
/// the curve as its parameter.
func p256Algorithm() -> Array[UInt8] {
    var algorithm = DER.objectIdentifier(ecPublicKeyOID());
    algorithm.append(contentsOf: DER.objectIdentifier(p256OID()));
    DER.sequence(algorithm)
}

/// Checks that an AlgorithmIdentifier names id-ecPublicKey on P-256.
/// Throws `.UnsupportedAlgorithm` for another algorithm or curve.
func expectP256Algorithm(mutating algorithm: DERReader) -> () throws CryptoError {
    let oid = try algorithm.readObjectIdentifier();
    if not bytesEqual(oid, ecPublicKeyOID()) { throw CryptoError.UnsupportedAlgorithm; }
    let curve = try algorithm.readObjectIdentifier();
    if not bytesEqual(curve, p256OID()) { throw CryptoError.UnsupportedAlgorithm; }
    try algorithm.finish();
    return .Ok(());
}

/// Whether the next element is the context-specific `[number]`, which is
/// how DER marks an optional field as present.
func hasContext(reader: DERReader, number: UInt8) -> Bool {
    guard let some tag = reader.nextTag else { return false; }
    tag == DERTag.context(number)
}

/// A NIST P-256 (secp256r1, prime256v1) public key: a point on the curve.
///
/// It is the peer's half of an ECDH exchange as it stands. It can't
/// verify a signature alone, because ECDSA leaves the hash open: bind it
/// to one with `ECDSAVerifyingKey[H]`.
///
/// # Examples
///
/// ```
/// let key = try P256PublicKey(pemRepresentation: pem);
/// let es256 = ECDSAVerifyingKey[SHA256](key: key);
/// let ok = es256.isValidSignature(signature, for: message);
///
/// // From JWK fields (32 big-endian bytes each, base64url-decoded)
/// let key = try P256PublicKey(x: x, y: y);
/// ```
public struct P256PublicKey: DERRepresentable, Equatable, Hashable {
    private var encodedX: Array[UInt8];
    private var encodedY: Array[UInt8];

    /// Creates a key from the 32-byte big-endian affine coordinates, the
    /// form JWK's `x` and `y` take. Throws `.InvalidEncoding` unless
    /// both are 32 bytes, and `.InvalidKey` if the point is not on the
    /// curve.
    public init(x x: &Slice[UInt8], y y: &Slice[UInt8]) throws CryptoError {
        if x.count != 32 or y.count != 32 { throw CryptoError.InvalidEncoding; }
        if not P256Point.decoding(x: x, y: y).isSome { throw CryptoError.InvalidKey; }
        var encodedX: [UInt8] = [];
        encodedX.append(contentsOf: x);
        var encodedY: [UInt8] = [];
        encodedY.append(contentsOf: y);
        self.encodedX = encodedX;
        self.encodedY = encodedY;
    }

    /// Creates a key from the 65-byte uncompressed point `04 ‖ x ‖ y`
    /// (SEC 1 §2.3.3, ANSI X9.63). Compressed points are not supported.
    public init(x963Representation bytes: &Slice[UInt8]) throws CryptoError {
        if bytes.count != 65 { throw CryptoError.InvalidEncoding; }
        if bytes(0) != 0x04 { throw CryptoError.InvalidEncoding; }
        if not P256Point.decoding(x: bytes(1..<33), y: bytes(33..<65)).isSome { throw CryptoError.InvalidKey; }
        var encodedX: [UInt8] = [];
        encodedX.append(contentsOf: bytes(1..<33));
        var encodedY: [UInt8] = [];
        encodedY.append(contentsOf: bytes(33..<65));
        self.encodedX = encodedX;
        self.encodedY = encodedY;
    }

    /// A key from the affine coordinates of a point already known to be
    /// on the curve and not at infinity.
    init(validX x: Array[UInt8], y y: Array[UInt8]) {
        self.encodedX = x;
        self.encodedY = y;
    }

    /// The x coordinate as 32 big-endian bytes.
    public var x: Array[UInt8] { self.encodedX }

    /// The y coordinate as 32 big-endian bytes.
    public var y: Array[UInt8] { self.encodedY }

    /// The 65-byte uncompressed point `04 ‖ x ‖ y`.
    public var x963Representation: Array[UInt8] {
        var out: [UInt8] = [0x04];
        out.append(contentsOf: self.encodedX);
        out.append(contentsOf: self.encodedY);
        out
    }

    /// The key as a curve point. The coordinates were validated when the
    /// key was made, so this doesn't check them again.
    var point: P256Point {
        P256Point(x: P256FieldElement(bytes: self.encodedX), y: P256FieldElement(bytes: self.encodedY), z: P256FieldElement.one)
    }

    public func isEqual(to other: P256PublicKey) -> Bool {
        bytesEqual(self.encodedX, other.encodedX) and bytesEqual(self.encodedY, other.encodedY)
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.x963Representation.asSlice());
    }

    /// `"PUBLIC KEY"` (X.509 SubjectPublicKeyInfo).
    public static var pemLabel: String { "PUBLIC KEY" }

    /// Decodes a SubjectPublicKeyInfo P-256 key (RFC 5480 §2). Throws
    /// `.UnsupportedAlgorithm` for a key on any other curve.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = P256PublicKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.encodedX = key.encodedX;
        self.encodedY = key.encodedY;
    }

    static func decoding(der: &Slice[UInt8]) -> P256PublicKey throws CryptoError {
        var (algorithm, point) = try KeyEnvelope.readPublicKeyInfo(der);
        try expectP256Algorithm(algorithm);
        return P256PublicKey(x963Representation: point);
    }

    /// The key as SubjectPublicKeyInfo DER.
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.publicKeyInfo(p256Algorithm(), self.x963Representation)
    }
}

/// A NIST P-256 private key: a scalar in [1, n-1], as 32 big-endian
/// bytes (JWK's `d`).
///
/// It agrees on shared secrets directly (ECDH, as `KeyAgreementKey`). To
/// sign, bind it to a hash with `ECDSASigningKey[H]`.
///
/// Everything that touches the scalar runs in constant time: the curve
/// arithmetic uses complete formulas with no secret-dependent branch or
/// table index. The bytes are not wiped from memory when the key is
/// dropped.
///
/// # Examples
///
/// ```
/// let key = P256PrivateKey.random();
/// let pem = key.pemRepresentation;              // PKCS #8, "PRIVATE KEY"
/// let same = try P256PrivateKey(pemRepresentation: pem);
///
/// // ECDH
/// let secret = try key.sharedSecret(with: peerPublicKey);
/// let sessionKey = HKDF[SHA256].deriveKey(from: secret, length: 32, info: context);
///
/// // ES256
/// let signer = ECDSASigningKey[SHA256](key: key);
/// let signature = signer.signature(for: message);
/// ```
public struct P256PrivateKey: KeyAgreementKey, ByteValue, Equatable, DERRepresentable {
    private var scalar: Array[UInt8];
    private var derived: P256PublicKey;

    public type PublicKey = P256PublicKey

    /// Creates a key from its 32-byte big-endian scalar. Returns null
    /// unless it is 32 bytes holding a value in [1, n-1].
    public init(bytes bytes: Array[UInt8])? {
        if not P256Scalar.isCanonical(bytes) { return null; }
        // The scalar is below n and not zero, so d·G is never infinity.
        let (x, y) = P256Point.generator.multiplied(by: bytes).affine();
        self.scalar = bytes;
        self.derived = P256PublicKey(validX: x, y: y);
    }

    /// A fresh key from the OS random source. Draws 32 bytes until they
    /// fall in [1, n-1], which all but one draw in 2³² does, so the
    /// result is uniform over the valid scalars.
    public static func random() -> P256PrivateKey {
        loop {
            if let some key = P256PrivateKey(bytes: randomBytes(count: 32)) { return key; }
        }
    }

    /// The 32-byte big-endian scalar.
    public var bytes: Array[UInt8] { self.scalar }

    /// The matching public key, d·G.
    public var publicKey: P256PublicKey { self.derived }

    /// ECDH (SEC 1 §3.3.1, NIST SP 800-56A §5.7.1.2): the x coordinate
    /// of d·Q as 32 bytes. P-256 has prime order and `peer` is checked
    /// to be on the curve when it is made, so the result is never the
    /// point at infinity and this does not throw in practice.
    public func sharedSecret(with peer: P256PublicKey) -> SharedSecret throws CryptoError {
        let product = peer.point.multiplied(by: self.scalar);
        if product.isInfinity == 1 { throw CryptoError.InvalidKey; }
        let (x, _) = product.affine();
        return .Ok(SharedSecret(unsafeRawBytes: x));
    }

    /// `"PRIVATE KEY"` (PKCS #8).
    public static var pemLabel: String { "PRIVATE KEY" }

    /// Decodes a PKCS #8 P-256 private key (RFC 5958, RFC 5915). Throws
    /// `.UnsupportedAlgorithm` for a key on any other curve.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = P256PrivateKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.scalar = key.scalar;
        self.derived = key.derived;
    }

    /// Decodes a bare SEC 1 `ECPrivateKey` (RFC 5915), the body of an
    /// `EC PRIVATE KEY` PEM block. If it names a curve, that must be
    /// P-256; if it carries the public key, that must match.
    public init(sec1Representation der: &Slice[UInt8]) throws CryptoError {
        let decoded = P256PrivateKey.decodingSEC1(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.scalar = key.scalar;
        self.derived = key.derived;
    }

    /// Accepts `PRIVATE KEY` (PKCS #8) and `EC PRIVATE KEY` (SEC 1).
    public init(pemDocument document: PEMDocument) throws CryptoError {
        var decoded: P256PrivateKey throws CryptoError = .Err(CryptoError.InvalidEncoding);
        if document.label == "PRIVATE KEY" { decoded = P256PrivateKey.decoding(document.bytes); }
        if document.label == "EC PRIVATE KEY" { decoded = P256PrivateKey.decodingSEC1(document.bytes); }
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.scalar = key.scalar;
        self.derived = key.derived;
    }

    static func decoding(der: &Slice[UInt8]) -> P256PrivateKey throws CryptoError {
        var (algorithm, wrapped) = try KeyEnvelope.readPrivateKeyInfo(der);
        try expectP256Algorithm(algorithm);
        return P256PrivateKey.decodingSEC1(wrapped);
    }

    static func decodingSEC1(der: &Slice[UInt8]) -> P256PrivateKey throws CryptoError {
        var copy: [UInt8] = [];
        copy.append(contentsOf: der);
        var outer = DERReader(bytes: copy);
        var fields = try outer.readSequence();
        try outer.finish();
        let version = try fields.readSmallInteger();
        if version != 1 { throw CryptoError.InvalidEncoding; }
        let raw = try fields.readOctetString();
        if raw.count != 32 { throw CryptoError.InvalidEncoding; }
        guard let some key = P256PrivateKey(bytes: raw) else { throw CryptoError.InvalidKey; }

        // [0] parameters and [1] publicKey are both optional.
        if hasContext(fields, 0) {
            var parameters = try fields.readContext(0);
            let curve = try parameters.readObjectIdentifier();
            try parameters.finish();
            if not bytesEqual(curve, p256OID()) { throw CryptoError.UnsupportedAlgorithm; }
        }
        if hasContext(fields, 1) {
            var wrapper = try fields.readContext(1);
            let point = try wrapper.readBitString();
            try wrapper.finish();
            if not bytesEqual(point, key.derived.x963Representation) { throw CryptoError.InvalidKey; }
        }
        try fields.finish();
        return .Ok(key);
    }

    /// The SEC 1 `ECPrivateKey` fields: version 1, the scalar, then the
    /// curve when `namingCurve` is set, then the public key.
    func ecPrivateKey(namingCurve namingCurve: Bool) -> Array[UInt8] {
        var fields = DER.unsignedInteger(Array[UInt8](repeating: 1, count: 1));
        fields.append(contentsOf: DER.octetString(self.scalar));
        if namingCurve { fields.append(contentsOf: DER.context(0, DER.objectIdentifier(p256OID()))); }
        fields.append(contentsOf: DER.context(1, DER.bitString(self.derived.x963Representation)));
        DER.sequence(fields)
    }

    /// The key as PKCS #8 DER, byte for byte what OpenSSL writes: the
    /// curve in the outer AlgorithmIdentifier, the public key included.
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.privateKeyInfo(p256Algorithm(), self.ecPrivateKey(namingCurve: false))
    }

    /// The key as a bare SEC 1 `ECPrivateKey`, naming the curve. Wrap it
    /// in `PEMDocument(label: "EC PRIVATE KEY", bytes:)` for the PEM
    /// form older tools expect.
    public var sec1Representation: Array[UInt8] { self.ecPrivateKey(namingCurve: true) }
}
