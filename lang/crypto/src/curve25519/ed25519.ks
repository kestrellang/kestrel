module crypto.curve25519

import crypto.bytes.(ByteValue, constantTimeEquals)
import crypto.der.(DERRepresentable, PrivateKeyRepresentable, DERReader, DER, KeyEnvelope)
import crypto.digest.(SHA512)
import crypto.error.(CryptoError)
import crypto.random.(RandomlyGenerated, randomBytes)
import crypto.secret.(SecretBytes)
import crypto.signature.(Signature, SigningKey, VerifyingKey)

/// The Ed25519 OID 1.3.101.112 (RFC 8410), DER-encoded.
func ed25519OID() -> Array[UInt8] { [0x2b, 0x65, 0x70] }

/// An Ed25519 private key (RFC 8032): a 32-byte seed.
///
/// Signatures are deterministic: the same key and message always give
/// the same 64 bytes, and no random numbers are needed to sign. All
/// secret-dependent arithmetic is constant-time.
///
/// Like `SymmetricKey`, a private key is not `Hashable` and not
/// formattable, so it can't end up in a dictionary or a log line by
/// accident. `==` is constant-time, and the secret is overwritten when
/// the last copy is dropped.
///
/// # Examples
///
/// ```
/// let key = Ed25519PrivateKey.random();
/// let signature = key.signature(for: "hello".bytes);
/// let ok = key.publicKey.isValidSignature(signature, for: "hello".bytes);
///
/// // Store and reload
/// let pem = key.pemRepresentation;
/// let same = try Ed25519PrivateKey(pemRepresentation: pem);
/// ```
public struct Ed25519PrivateKey: SigningKey, ByteValue, RandomlyGenerated, Equatable, PrivateKeyRepresentable {
    private var seed: SecretBytes;
    /// The clamped secret scalar: the first half of SHA-512(seed).
    private var scalar: SecretBytes;
    /// The nonce prefix: the second half of SHA-512(seed).
    private var prefix: SecretBytes;
    /// The encoded public point, computed once so signing needs only one
    /// scalar multiplication.
    private var publicBytes: Array[UInt8];

    public type PublicKey = Ed25519PublicKey

    /// Creates a key from its 32-byte seed. Returns null for any other
    /// length.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != 32 { return null; }
        let expanded = SHA512.hash(bytes).bytes;
        var scalar = expanded(0..<32).toOwned();
        scalar(0) = scalar(0) & 248;
        scalar(31) = (scalar(31) & 127) | 64;
        self.seed = SecretBytes(copying: bytes);
        self.publicBytes = EdwardsPoint.basePoint.multiplied(by: scalar).encoded();
        self.scalar = SecretBytes(copying: scalar);
        self.prefix = SecretBytes(copying: expanded(32..<64));
    }

    /// A fresh key from a random 32-byte seed.
    public static func random() -> Ed25519PrivateKey {
        Ed25519PrivateKey(bytes: randomBytes(count: 32)).expect("32 bytes is a valid seed")
    }

    /// The 32-byte seed.
    public var bytes: Array[UInt8] { self.seed.bytes }

    public var publicKey: Ed25519PublicKey { Ed25519PublicKey(valid: self.publicBytes) }

    /// Signs `message` (RFC 8032 §5.1.6). The signature is 64 bytes.
    public func signature(for message: &Slice[UInt8]) -> Signature {
        // r = SHA-512(prefix ‖ M) mod L, R = r·B
        var nonceHash = SHA512();
        nonceHash.update(self.prefix.bytes);
        nonceHash.update(message);
        let r = reduceScalar(nonceHash.finalize().bytes);
        let encodedR = EdwardsPoint.basePoint.multiplied(by: r).encoded();

        // k = SHA-512(R ‖ A ‖ M) mod L, S = (r + k·a) mod L
        let k = challenge(encodedR, self.publicBytes, message);
        let s = multiplyAddScalars(k, self.scalar.bytes, r);

        var out: [UInt8] = [];
        out.append(contentsOf: encodedR);
        out.append(contentsOf: s);
        Signature(bytes: out)
    }

    /// `"PRIVATE KEY"` (PKCS #8).
    public static var pemLabel: String { "PRIVATE KEY" }

    /// Decodes a PKCS #8 Ed25519 private key (RFC 8410 §7).
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = Ed25519PrivateKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.seed = key.seed;
        self.scalar = key.scalar;
        self.prefix = key.prefix;
        self.publicBytes = key.publicBytes;
    }

    static func decoding(der: &Slice[UInt8]) -> Ed25519PrivateKey throws CryptoError {
        var (algorithm, wrapped) = try KeyEnvelope.readPrivateKeyInfo(der);
        try KeyEnvelope.expectBareAlgorithm(algorithm, ed25519OID());
        // The key is an OCTET STRING inside the PKCS #8 OCTET STRING.
        var inner = DERReader(bytes: wrapped);
        let seed = try inner.readOctetString();
        try inner.finish();
        guard let some key = Ed25519PrivateKey(bytes: seed) else { throw CryptoError.InvalidEncoding; }
        return .Ok(key);
    }

    /// The key as PKCS #8 DER (RFC 8410 §7).
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.privateKeyInfo(KeyEnvelope.bareAlgorithm(ed25519OID()), DER.octetString(self.seed.bytes))
    }
}

/// An Ed25519 public key (RFC 8032): a 32-byte compressed curve point.
///
/// # Examples
///
/// ```
/// guard let some key = Ed25519PublicKey(base64: encoded) else { return false; }
/// key.isValidSignature(Signature(bytes: signatureBytes), for: message)
/// ```
public struct Ed25519PublicKey: VerifyingKey, ByteValue, Equatable, Hashable, DERRepresentable {
    private var storage: Array[UInt8];

    /// Creates a key from its 32-byte encoding. Returns null unless the
    /// bytes are the canonical encoding of a point on the curve.
    ///
    /// That includes the few points of small order, as in the RFC. For such
    /// a key anyone can make signatures that match many messages, so a
    /// valid signature says nothing about who holds an untrusted key.
    public init(bytes bytes: &Slice[UInt8])? {
        let encoded = bytes.toOwned();
        if not EdwardsPoint.decoding(encoded).isSome { return null; }
        self.storage = encoded;
    }

    /// Wraps bytes already known to be a valid encoding.
    init(valid bytes: Array[UInt8]) {
        self.storage = bytes;
    }

    /// The 32-byte encoding.
    public var bytes: Array[UInt8] { self.storage }

    /// Verifies an Ed25519 signature (RFC 8032 §5.1.7).
    ///
    /// Strict where the RFC leaves room: the signature must be 64 bytes
    /// with `S` below the group order, and `R` is compared in its encoded
    /// form, so a signature has exactly one accepted encoding. The check
    /// is the cofactorless equation `S·B = R + k·A`.
    public func isValidSignature(signature: Signature, for message: &Slice[UInt8]) -> Bool {
        let bytes = signature.bytes;
        if bytes.count != 64 { return false; }
        if not isCanonicalScalar(bytes(32..<64)) { return false; }
        guard let some a = EdwardsPoint.decoding(self.storage) else { return false; }

        var encodedR: [UInt8] = [];
        encodedR.append(contentsOf: bytes(0..<32));
        var s: [UInt8] = [];
        s.append(contentsOf: bytes(32..<64));
        let k = challenge(encodedR, self.storage, message);

        // R' = S·B - k·A must encode to the signature's R.
        let sB = EdwardsPoint.basePoint.multiplied(by: s);
        let kA = a.negated().multiplied(by: k);
        constantTimeEquals(sB.added(to: kA).encoded(), encodedR)
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.storage.asSlice());
    }

    /// `"PUBLIC KEY"` (X.509 SubjectPublicKeyInfo).
    public static var pemLabel: String { "PUBLIC KEY" }

    /// Decodes a SubjectPublicKeyInfo Ed25519 key (RFC 8410 §4).
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = Ed25519PublicKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.storage = key.storage;
    }

    static func decoding(der: &Slice[UInt8]) -> Ed25519PublicKey throws CryptoError {
        var (algorithm, encoded) = try KeyEnvelope.readPublicKeyInfo(der);
        try KeyEnvelope.expectBareAlgorithm(algorithm, ed25519OID());
        if encoded.count != 32 { throw CryptoError.InvalidEncoding; }
        guard let some key = Ed25519PublicKey(bytes: encoded) else { throw CryptoError.InvalidKey; }
        return .Ok(key);
    }

    /// The key as SubjectPublicKeyInfo DER (RFC 8410 §4).
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.publicKeyInfo(KeyEnvelope.bareAlgorithm(ed25519OID()), self.storage)
    }
}

/// The Ed25519 challenge scalar k = SHA-512(R ‖ A ‖ M) mod L.
func challenge(encodedR: &Slice[UInt8], publicKey: &Slice[UInt8], message: &Slice[UInt8]) -> Array[UInt8] {
    var hasher = SHA512();
    hasher.update(encodedR);
    hasher.update(publicKey);
    hasher.update(message);
    reduceScalar(hasher.finalize().bytes)
}
