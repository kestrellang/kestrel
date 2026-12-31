module crypto.ec

import crypto.agreement.(KeyAgreementKey, KeyAgreementPublicKey, SharedSecret)
import crypto.bytes.(ByteValue)
import crypto.der.(DERRepresentable, PrivateKeyRepresentable, DERReader, DERTag, DER, KeyEnvelope, bytesEqual, unexpectedLabel)
import crypto.error.(CryptoError)
import crypto.pem.(PEMDocument)
import crypto.random.(RandomlyGenerated, randomBytes)
import crypto.secret.(SecretBytes)

/// The id-ecPublicKey OID 1.2.840.10045.2.1 (RFC 5480), DER-encoded.
func ecPublicKeyOID() -> Array[UInt8] { [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01] }

/// The AlgorithmIdentifier both key envelopes carry: id-ecPublicKey with
/// the curve as its parameter.
func curveAlgorithm[C]() -> Array[UInt8] where C: NISTCurve {
    var algorithm = DER.objectIdentifier(ecPublicKeyOID());
    algorithm.append(contentsOf: DER.objectIdentifier(C.objectIdentifier));
    DER.sequence(algorithm)
}

/// Checks that an AlgorithmIdentifier names id-ecPublicKey on `C`.
/// Throws `.UnsupportedAlgorithm` for another algorithm or curve.
func expectCurveAlgorithm[C](mutating algorithm: DERReader) -> () throws CryptoError where C: NISTCurve {
    let oid = try algorithm.readObjectIdentifier();
    if not bytesEqual(oid, ecPublicKeyOID()) { throw CryptoError.UnsupportedAlgorithm; }
    let curve = try algorithm.readObjectIdentifier();
    if not bytesEqual(curve, C.objectIdentifier) { throw CryptoError.UnsupportedAlgorithm; }
    try algorithm.finish();
    return .Ok(());
}

/// Whether the next element is the context-specific `[number]`, which is
/// how DER marks an optional field as present.
func hasContext(reader: DERReader, number: UInt8) -> Bool {
    guard let some tag = reader.nextTag else { return false; }
    tag == DERTag.context(number)
}

/// A public key on the NIST curve `C`, which is `P256`, `P384` or
/// `P521`: a point on the curve.
///
/// It is the peer's half of an ECDH exchange as it stands. It can't
/// verify a signature alone, because ECDSA leaves the hash open: bind it
/// to one with `ECDSAVerifyingKey[C, H]`.
///
/// # Examples
///
/// ```
/// let key = try ECPublicKey[P256](pemRepresentation: pem);
/// let es256 = ECDSAVerifyingKey[P256, SHA256](key: key);
/// let ok = es256.isValidSignature(signature, for: message);
///
/// // From JWK fields (32 big-endian bytes each, base64url-decoded)
/// let key = try ECPublicKey[P256](x: x, y: y);
/// ```
public struct ECPublicKey[C]: KeyAgreementPublicKey, DERRepresentable, Equatable, Hashable where C: NISTCurve {
    private var encodedX: Array[UInt8];
    private var encodedY: Array[UInt8];

    /// Creates a key from the big-endian affine coordinates, the form
    /// JWK's `x` and `y` take. Throws `.InvalidEncoding` unless both are
    /// `C.coordinateSize` bytes, and `.InvalidKey` if the point is not on
    /// the curve.
    public init(x x: &Slice[UInt8], y y: &Slice[UInt8]) throws CryptoError {
        if x.count != C.coordinateSize or y.count != C.coordinateSize { throw CryptoError.InvalidEncoding; }
        if not CurvePoint[C].decoding(x: x, y: y).isSome { throw CryptoError.InvalidKey; }
        self.encodedX = x.toOwned();
        self.encodedY = y.toOwned();
    }

    /// Creates a key from the uncompressed point `04 ‖ x ‖ y` (SEC 1
    /// §2.3.3, ANSI X9.63). Compressed points are not supported.
    public init(x963Representation bytes: &Slice[UInt8]) throws CryptoError {
        let size = C.coordinateSize;
        if bytes.count != 1 + 2 * size { throw CryptoError.InvalidEncoding; }
        if bytes(0) != 0x04 { throw CryptoError.InvalidEncoding; }
        let x = bytes(1..<(1 + size)).toOwned();
        let y = bytes((1 + size)..<bytes.count).toOwned();
        if not CurvePoint[C].decoding(x: x, y: y).isSome { throw CryptoError.InvalidKey; }
        self.encodedX = x;
        self.encodedY = y;
    }

    /// A key from the affine coordinates of a point already known to be
    /// on the curve and not at infinity.
    init(validX x: Array[UInt8], y y: Array[UInt8]) {
        self.encodedX = x;
        self.encodedY = y;
    }

    /// The x coordinate as `C.coordinateSize` big-endian bytes.
    public var x: Array[UInt8] { self.encodedX }

    /// The y coordinate as `C.coordinateSize` big-endian bytes.
    public var y: Array[UInt8] { self.encodedY }

    /// The uncompressed point `04 ‖ x ‖ y`.
    public var x963Representation: Array[UInt8] {
        var out: [UInt8] = [0x04];
        out.append(contentsOf: self.encodedX);
        out.append(contentsOf: self.encodedY);
        out
    }

    /// Creates a key from the bytes a peer sent: the uncompressed point.
    public init(wireBytes bytes: &Slice[UInt8]) throws CryptoError {
        let decoded = ECPublicKey[C](x963Representation: bytes);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.encodedX = key.encodedX;
        self.encodedY = key.encodedY;
    }

    /// The bytes to send to a peer: the uncompressed point, as TLS 1.3
    /// and HPKE use.
    public var wireBytes: Array[UInt8] { self.x963Representation }

    /// The key as a curve point. The coordinates were validated when the
    /// key was made, so this doesn't check them again.
    var point: CurvePoint[C] {
        CurvePoint[C](x: C.Field(bytes: self.encodedX), y: C.Field(bytes: self.encodedY), z: C.Field.one)
    }

    public func isEqual(to other: ECPublicKey[C]) -> Bool {
        bytesEqual(self.encodedX, other.encodedX) and bytesEqual(self.encodedY, other.encodedY)
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.x963Representation.asSlice());
    }

    /// `"PUBLIC KEY"` (X.509 SubjectPublicKeyInfo).
    public static var pemLabel: String { "PUBLIC KEY" }

    /// Decodes a SubjectPublicKeyInfo key (RFC 5480 §2). Throws
    /// `.UnsupportedAlgorithm` for a key on any other curve.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = ECPublicKey[C].decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.encodedX = key.encodedX;
        self.encodedY = key.encodedY;
    }

    static func decoding(der: &Slice[UInt8]) -> ECPublicKey[C] throws CryptoError {
        var (algorithm, point) = try KeyEnvelope.readPublicKeyInfo(der);
        try expectCurveAlgorithm[C](algorithm);
        return ECPublicKey[C](x963Representation: point);
    }

    /// The key as SubjectPublicKeyInfo DER.
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.publicKeyInfo(curveAlgorithm[C](), self.x963Representation)
    }
}

/// A private key on the NIST curve `C`, which is `P256`, `P384` or
/// `P521`: a scalar in [1, n-1], as `C.coordinateSize` big-endian bytes
/// (JWK's `d`).
///
/// It agrees on shared secrets directly (ECDH, as `KeyAgreementKey`). To
/// sign, bind it to a hash with `ECDSASigningKey[C, H]`.
///
/// Everything that touches the scalar runs in constant time: the curve
/// arithmetic uses complete formulas with no secret-dependent branch or
/// table index. The scalar is overwritten when the last copy of the key
/// is dropped.
///
/// # Examples
///
/// ```
/// let key = ECPrivateKey[P256].random();
/// let pem = key.pemRepresentation;              // PKCS #8, "PRIVATE KEY"
/// let same = try ECPrivateKey[P256](pemRepresentation: pem);
///
/// // ECDH
/// let secret = try key.sharedSecret(with: peerPublicKey);
/// let sessionKey = try HKDF[SHA256].deriveKey(from: secret, length: 32, info: context);
///
/// // ES256
/// let signer = ECDSASigningKey[P256, SHA256](key: key);
/// let signature = signer.signature(for: message);
/// ```
public struct ECPrivateKey[C]: KeyAgreementKey, ByteValue, Equatable, PrivateKeyRepresentable where C: NISTCurve {
    private var scalar: SecretBytes;
    private var derived: ECPublicKey[C];

    public type PublicKey = ECPublicKey[C]

    /// Creates a key from its big-endian scalar. Returns null unless it
    /// is `C.coordinateSize` bytes holding a value in [1, n-1].
    public init(bytes bytes: &Slice[UInt8])? {
        if not CurveScalar[C].isCanonical(bytes) { return null; }
        // The scalar is below n and not zero, so d·G is never infinity.
        let (x, y) = CurvePoint[C].generator.multiplied(by: bytes).affine();
        self.scalar = SecretBytes(copying: bytes);
        self.derived = ECPublicKey[C](validX: x, y: y);
    }

    /// A fresh key from the OS random source. Draws as many bits as n has
    /// until they fall in [1, n-1], so the result is uniform over the
    /// valid scalars. The first draw all but always is.
    public static func random() -> ECPrivateKey[C] {
        // P-521's 66 bytes hold seven bits more than n.
        let topMask: UInt8 = 0xff >> (8 * C.coordinateSize - C.orderBitCount);
        loop {
            var bytes = randomBytes(count: C.coordinateSize);
            bytes(0) = bytes(0) & topMask;
            if let some key = ECPrivateKey[C](bytes: bytes) { return key; }
        }
    }

    /// The scalar as `C.coordinateSize` big-endian bytes.
    public var bytes: Array[UInt8] { self.scalar.bytes }

    /// The matching public key, d·G.
    public var publicKey: ECPublicKey[C] { self.derived }

    /// ECDH (SEC 1 §3.3.1, NIST SP 800-56A §5.7.1.2): the x coordinate
    /// of d·Q. The curves have prime order and `peer` is checked
    /// to be on the curve when it is made, so the result is never the
    /// point at infinity and this does not throw in practice.
    public func sharedSecret(with peer: ECPublicKey[C]) -> SharedSecret throws CryptoError {
        let product = peer.point.multiplied(by: self.scalar.bytes);
        if product.isInfinity == 1 { throw CryptoError.InvalidKey; }
        let (x, _) = product.affine();
        return .Ok(SharedSecret(unsafeRawBytes: x));
    }

    /// `"PRIVATE KEY"` (PKCS #8).
    public static var pemLabel: String { "PRIVATE KEY" }

    /// Decodes a PKCS #8 private key (RFC 5958, RFC 5915). Throws
    /// `.UnsupportedAlgorithm` for a key on any other curve.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = ECPrivateKey[C].decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.scalar = key.scalar;
        self.derived = key.derived;
    }

    /// Decodes a bare SEC 1 `ECPrivateKey` (RFC 5915), the body of an
    /// `EC PRIVATE KEY` PEM block. If it names a curve, that must be
    /// `C`; if it carries the public key, that must match.
    public init(sec1Representation der: &Slice[UInt8]) throws CryptoError {
        let decoded = ECPrivateKey[C].decodingSEC1(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.scalar = key.scalar;
        self.derived = key.derived;
    }

    /// Accepts `PRIVATE KEY` (PKCS #8) and `EC PRIVATE KEY` (SEC 1).
    public init(pemDocument document: PEMDocument) throws CryptoError {
        var decoded: ECPrivateKey[C] throws CryptoError = .Err(unexpectedLabel(document.label, "PRIVATE KEY"));
        if document.label == "PRIVATE KEY" { decoded = ECPrivateKey[C].decoding(document.bytes); }
        if document.label == "EC PRIVATE KEY" { decoded = ECPrivateKey[C].decodingSEC1(document.bytes); }
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.scalar = key.scalar;
        self.derived = key.derived;
    }

    static func decoding(der: &Slice[UInt8]) -> ECPrivateKey[C] throws CryptoError {
        var (algorithm, wrapped) = try KeyEnvelope.readPrivateKeyInfo(der);
        try expectCurveAlgorithm[C](algorithm);
        return ECPrivateKey[C].decodingSEC1(wrapped);
    }

    static func decodingSEC1(der: &Slice[UInt8]) -> ECPrivateKey[C] throws CryptoError {
        var outer = DERReader(bytes: der);
        var fields = try outer.readSequence();
        try outer.finish();
        let version = try fields.readSmallInteger();
        if version != 1 { throw CryptoError.InvalidEncoding; }
        let raw = try fields.readOctetString();
        if raw.count != C.coordinateSize { throw CryptoError.InvalidEncoding; }
        guard let some key = ECPrivateKey[C](bytes: raw) else { throw CryptoError.InvalidKey; }

        // [0] parameters and [1] publicKey are both optional.
        if hasContext(fields, 0) {
            var parameters = try fields.readContext(0);
            let curve = try parameters.readObjectIdentifier();
            try parameters.finish();
            if not bytesEqual(curve, C.objectIdentifier) { throw CryptoError.UnsupportedAlgorithm; }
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
        fields.append(contentsOf: DER.octetString(self.scalar.bytes));
        if namingCurve { fields.append(contentsOf: DER.context(0, DER.objectIdentifier(C.objectIdentifier))); }
        fields.append(contentsOf: DER.context(1, DER.bitString(self.derived.x963Representation)));
        DER.sequence(fields)
    }

    /// The key as PKCS #8 DER, byte for byte what OpenSSL writes: the
    /// curve in the outer AlgorithmIdentifier, the public key included.
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.privateKeyInfo(curveAlgorithm[C](), self.ecPrivateKey(namingCurve: false))
    }

    /// The key as a bare SEC 1 `ECPrivateKey`, naming the curve. Wrap it
    /// in `PEMDocument(label: "EC PRIVATE KEY", bytes:)` for the PEM
    /// form older tools expect.
    public var sec1Representation: Array[UInt8] { self.ecPrivateKey(namingCurve: true) }
}
