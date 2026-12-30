module crypto.kem

import crypto.bytes.(ByteValue)
import crypto.curve25519.(montgomeryLadder, x25519BasePoint)
import crypto.der.(DERRepresentable, PrivateKeyRepresentable, KeyEnvelope)
import crypto.digest.(SHA3_256, SHAKE256)
import crypto.error.(CryptoError)
import crypto.key.(SymmetricKey)
import crypto.mlkem.(MLKEM768, MLKEMPrivateKey, MLKEMPublicKey)
import crypto.random.(randomBytes)
import crypto.secret.(SecretBytes)

/// The X-Wing OID 1.3.6.1.4.1.62253.25722, DER-encoded.
func xwingOID() -> Array[UInt8] { [0x2b, 0x06, 0x01, 0x04, 0x01, 0x83, 0xe6, 0x2d, 0x81, 0xc8, 0x7a] }

/// An X-Wing private key: ML-KEM-768 and X25519 combined, so that the
/// result is safe as long as either of them is. That covers both a quantum
/// computer, which breaks X25519, and a weakness that might still be found
/// in ML-KEM.
///
/// This is the key encapsulation to use when nothing prescribes another.
/// The specification (draft-connolly-cfrg-xwing-kem) is widely implemented
/// but not a published standard yet.
///
/// A key is a 32-byte seed. Like `SymmetricKey` it isn't formattable, `==`
/// is constant-time, and the secrets are overwritten when the last copy is
/// dropped.
///
/// # Examples
///
/// ```
/// let mine = XWingPrivateKey.random();
/// let made = try mine.publicKey.encapsulate();        // by the peer
/// let key = try mine.decapsulate(made.ciphertext);    // key == made.sharedKey
/// ```
public struct XWingPrivateKey: KEMKey, ByteValue, Equatable, PrivateKeyRepresentable {
    private var seed: SecretBytes;
    private var latticeKey: MLKEMPrivateKey[MLKEM768];
    private var curveKey: SecretBytes;
    private var curvePublicKey: Array[UInt8];

    public type PublicKey = XWingPublicKey

    /// Creates a key from its 32-byte seed. Returns null for any other
    /// length.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != 32 { return null; }
        var shake = SHAKE256();
        shake.update(bytes);
        var stream = shake.reader();
        let latticeSeed = SecretBytes(copying: stream.read(count: 64));
        let curveKey = SecretBytes(copying: stream.read(count: 32));
        self.seed = SecretBytes(copying: bytes);
        self.latticeKey = MLKEMPrivateKey[MLKEM768](bytes: latticeSeed.bytes).expect("64 bytes is a valid seed");
        self.curvePublicKey = montgomeryLadder(curveKey.bytes, x25519BasePoint());
        self.curveKey = curveKey;
    }

    /// A fresh key from a random seed.
    public static func random() -> XWingPrivateKey {
        XWingPrivateKey(bytes: randomBytes(count: 32)).expect("32 bytes is a valid seed")
    }

    /// The 32-byte seed.
    public var bytes: Array[UInt8] { self.seed.bytes }

    public var publicKey: XWingPublicKey { XWingPublicKey(latticeKey: self.latticeKey.publicKey, curveKey: self.curvePublicKey) }

    /// The key that `encapsulate` returned along with `ciphertext`: always
    /// 32 bytes. See `KEMKey.decapsulate`.
    public func decapsulate(ciphertext: &Slice[UInt8]) -> SymmetricKey throws CryptoError {
        if ciphertext.count != 1120 { throw CryptoError.InvalidEncoding; }
        let curveCiphertext = ciphertext(1088..<1120).toOwned();
        let latticeSecret = try self.latticeKey.decapsulate(ciphertext(0..<1088));
        let curveSecret = SecretBytes(copying: montgomeryLadder(self.curveKey.bytes, curveCiphertext));
        return .Ok(combined(latticeSecret, curveSecret, curveCiphertext, self.curvePublicKey));
    }

    /// `"PRIVATE KEY"` (PKCS #8).
    public static var pemLabel: String { "PRIVATE KEY" }

    /// Decodes a PKCS #8 X-Wing private key.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = XWingPrivateKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.seed = key.seed;
        self.latticeKey = key.latticeKey;
        self.curveKey = key.curveKey;
        self.curvePublicKey = key.curvePublicKey;
    }

    static func decoding(der: &Slice[UInt8]) -> XWingPrivateKey throws CryptoError {
        var (algorithm, seed) = try KeyEnvelope.readPrivateKeyInfo(der);
        try KeyEnvelope.expectBareAlgorithm(algorithm, xwingOID());
        guard let some key = XWingPrivateKey(bytes: seed) else { throw CryptoError.InvalidEncoding; }
        return .Ok(key);
    }

    /// The key as PKCS #8 DER.
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.privateKeyInfo(KeyEnvelope.bareAlgorithm(xwingOID()), self.seed.bytes)
    }
}

/// An X-Wing public key: 1,216 bytes, an ML-KEM-768 key and then an X25519
/// key. See `XWingPrivateKey`.
public struct XWingPublicKey: KEMPublicKey, ByteValue, Equatable, Hashable, DERRepresentable {
    private var latticeKey: MLKEMPublicKey[MLKEM768];
    private var curveKey: Array[UInt8];

    /// Creates a key from its encoding. Returns null for any other length,
    /// or if the ML-KEM part isn't the encoding of a key.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != 1216 { return null; }
        guard let some latticeKey = MLKEMPublicKey[MLKEM768](bytes: bytes(0..<1184)) else { return null; }
        self.latticeKey = latticeKey;
        self.curveKey = bytes(1184..<1216).toOwned();
    }

    public init(wireBytes bytes: &Slice[UInt8]) throws CryptoError {
        guard let some key = XWingPublicKey(bytes: bytes) else { throw CryptoError.InvalidEncoding; }
        self = key;
    }

    init(latticeKey latticeKey: MLKEMPublicKey[MLKEM768], curveKey curveKey: Array[UInt8]) {
        self.latticeKey = latticeKey;
        self.curveKey = curveKey;
    }

    /// The encoded key.
    public var bytes: Array[UInt8] {
        var out = self.latticeKey.bytes;
        out.append(contentsOf: self.curveKey);
        out
    }

    public var wireBytes: Array[UInt8] { self.bytes }

    /// Makes a random key and encrypts it to this one. The ciphertext is
    /// 1,120 bytes. Never throws: every key that loads is usable.
    public func encapsulate() -> EncapsulatedKey throws CryptoError {
        let randomness = SecretBytes(copying: randomBytes(count: 64));
        return .Ok(self.encapsulate(randomness: randomness.bytes));
    }

    /// Encapsulates with the given 64 bytes instead of random ones.
    /// Internal: for test vectors.
    func encapsulate(randomness randomness: &Slice[UInt8]) -> EncapsulatedKey {
        let made = self.latticeKey.encapsulate(message: randomness(0..<32));
        let ephemeral = SecretBytes(copying: randomness(32..<64));
        let curveCiphertext = montgomeryLadder(ephemeral.bytes, x25519BasePoint());
        let curveSecret = SecretBytes(copying: montgomeryLadder(ephemeral.bytes, self.curveKey));
        var ciphertext = made.ciphertext;
        ciphertext.append(contentsOf: curveCiphertext);
        EncapsulatedKey(sharedKey: combined(made.sharedKey, curveSecret, curveCiphertext, self.curveKey), ciphertext: ciphertext)
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.bytes.asSlice());
    }

    /// `"PUBLIC KEY"` (X.509 SubjectPublicKeyInfo).
    public static var pemLabel: String { "PUBLIC KEY" }

    /// Decodes a SubjectPublicKeyInfo X-Wing key.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        let decoded = XWingPublicKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self = key;
    }

    static func decoding(der: &Slice[UInt8]) -> XWingPublicKey throws CryptoError {
        var (algorithm, encoded) = try KeyEnvelope.readPublicKeyInfo(der);
        try KeyEnvelope.expectBareAlgorithm(algorithm, xwingOID());
        return XWingPublicKey(wireBytes: encoded);
    }

    /// The key as SubjectPublicKeyInfo DER.
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.publicKeyInfo(KeyEnvelope.bareAlgorithm(xwingOID()), self.bytes)
    }
}

/// The combiner. It doesn't hash the ML-KEM ciphertext, because ML-KEM's own
/// secret already depends on it. A degenerate X25519 result isn't an error
/// here: the ML-KEM secret still protects the key.
func combined(latticeSecret: SymmetricKey, curveSecret: SecretBytes, curveCiphertext: Array[UInt8], curveKey: Array[UInt8]) -> SymmetricKey {
    let label: [UInt8] = [0x5c, 0x2e, 0x2f, 0x2f, 0x5e, 0x5c];
    var hash = SHA3_256();
    hash.update(latticeSecret.bytes);
    hash.update(curveSecret.bytes);
    hash.update(curveCiphertext);
    hash.update(curveKey);
    hash.update(label);
    SymmetricKey(bytes: hash.finalize().bytes)
}
