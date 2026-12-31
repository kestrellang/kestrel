module crypto.mlkem

import crypto.bytes.(ByteValue, constantTimeEquals)
import crypto.der.(DERRepresentable, PrivateKeyRepresentable, KeyEnvelope)
import crypto.error.(CryptoError)
import crypto.kem.(EncapsulatedKey, KEMKey, KEMPublicKey)
import crypto.key.(SymmetricKey)
import crypto.random.(randomBytes)
import crypto.secret.(SecretBytes)

/// An ML-KEM private key (FIPS 203): a 64-byte seed. ML-KEM is the
/// standard key encapsulation that a quantum computer isn't known to break.
///
/// Prefer `XWingPrivateKey` when nothing prescribes plain ML-KEM. It adds
/// X25519, so that it stays safe if a weakness turns up in ML-KEM, which is
/// young.
///
/// The key is a seed because that is the form meant for storing: other
/// programs may show the 2,400 or 3,168 bytes it expands to instead, which
/// can't be loaded here. Like `SymmetricKey` it isn't formattable, `==` is
/// constant-time, and the secrets are overwritten when the last copy is
/// dropped.
///
/// # Examples
///
/// ```
/// let mine = MLKEMPrivateKey[MLKEM768].random();
/// let made = try mine.publicKey.encapsulate();        // by the peer
/// let key = try mine.decapsulate(made.ciphertext);    // key == made.sharedKey
/// ```
public struct MLKEMPrivateKey[P]: KEMKey, ByteValue, Equatable, PrivateKeyRepresentable where P: MLKEMParameters {
    private var seed: SecretBytes;
    private var expanded: DecapsulationKey[P];

    public type PublicKey = MLKEMPublicKey[P]

    /// Creates a key from its 64-byte seed, `d ‖ z`. Returns null for any
    /// other length.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != 64 { return null; }
        self.seed = SecretBytes(copying: bytes);
        self.expanded = DecapsulationKey[P].generate(bytes);
    }

    /// A fresh key from a random seed.
    public static func random() -> MLKEMPrivateKey[P] {
        MLKEMPrivateKey[P](bytes: randomBytes(count: 64)).expect("64 bytes is a valid seed")
    }

    /// The 64-byte seed.
    public var bytes: Array[UInt8] { self.seed.bytes }

    public var publicKey: MLKEMPublicKey[P] { MLKEMPublicKey[P](key: self.expanded.encryptionKey) }

    /// The key that `encapsulate` returned along with `ciphertext`: always
    /// 32 bytes. See `KEMKey.decapsulate`.
    public func decapsulate(ciphertext: &Slice[UInt8]) -> SymmetricKey throws CryptoError {
        if ciphertext.count != P.ciphertextSize { throw CryptoError.InvalidEncoding; }
        return .Ok(SymmetricKey(storage: self.expanded.decapsulate(ciphertext)));
    }

    /// `"PRIVATE KEY"` (PKCS #8).
    public static var pemLabel: String { "PRIVATE KEY" }

    /// Decodes a PKCS #8 ML-KEM private key (RFC 9935 §6). Throws
    /// `.UnsupportedAlgorithm` if it holds only the expanded key, and
    /// `.InvalidKey` if it holds one that the seed doesn't make.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = MLKEMPrivateKey[P].decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.seed = key.seed;
        self.expanded = key.expanded;
    }

    static func decoding(der: &Slice[UInt8]) -> MLKEMPrivateKey[P] throws CryptoError {
        var (algorithm, wrapped) = try KeyEnvelope.readPrivateKeyInfo(der);
        try KeyEnvelope.expectBareAlgorithm(algorithm, P.objectIdentifier);
        let (seed, expanded) = try KeyEnvelope.readSeed(wrapped);
        guard let some key = MLKEMPrivateKey[P](bytes: seed) else { throw CryptoError.InvalidEncoding; }
        if let some bytes = expanded {
            if not constantTimeEquals(bytes, key.expanded.encoded()) { throw CryptoError.InvalidKey; }
        }
        return .Ok(key);
    }

    /// The key as PKCS #8 DER, with only the seed.
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.privateKeyInfo(KeyEnvelope.bareAlgorithm(P.objectIdentifier), KeyEnvelope.seedElement(self.seed.bytes))
    }
}

/// An ML-KEM public key (FIPS 203): 1,184 bytes for `MLKEM768`, 1,568 for
/// `MLKEM1024`.
public struct MLKEMPublicKey[P]: KEMPublicKey, ByteValue, Equatable, Hashable, DERRepresentable where P: MLKEMParameters {
    private var key: EncryptionKey[P];

    /// Creates a key from its encoding. Returns null for any other length,
    /// or if it isn't the encoding of a key (FIPS 203 §7.2).
    public init(bytes bytes: &Slice[UInt8])? {
        guard let some key = EncryptionKey[P](bytes: bytes) else { return null; }
        self.key = key;
    }

    public init(wireBytes bytes: &Slice[UInt8]) throws CryptoError {
        guard let some key = EncryptionKey[P](bytes: bytes) else { throw CryptoError.InvalidEncoding; }
        self.key = key;
    }

    init(key key: EncryptionKey[P]) { self.key = key; }

    /// The encoded key.
    public var bytes: Array[UInt8] { self.key.bytes }

    public var wireBytes: Array[UInt8] { self.key.bytes }

    /// Makes a random key and encrypts it to this one. The ciphertext is
    /// 1,088 bytes for `MLKEM768` and 1,568 for `MLKEM1024`. Never throws:
    /// every key that loads is usable.
    public func encapsulate() -> EncapsulatedKey throws CryptoError {
        let message = SecretBytes(copying: randomBytes(count: 32));
        return .Ok(self.encapsulate(message: message.bytes));
    }

    /// Encapsulates with the given 32 bytes instead of random ones.
    /// Internal: for building on and for test vectors.
    func encapsulate(message message: &Slice[UInt8]) -> EncapsulatedKey {
        let (shared, ciphertext) = self.key.encapsulate(message);
        EncapsulatedKey(sharedKey: SymmetricKey(storage: shared), ciphertext: ciphertext)
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.key.bytes.asSlice());
    }

    /// `"PUBLIC KEY"` (X.509 SubjectPublicKeyInfo).
    public static var pemLabel: String { "PUBLIC KEY" }

    /// Decodes a SubjectPublicKeyInfo ML-KEM key (RFC 9935 §4).
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        let decoded = MLKEMPublicKey[P].decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.key = key.key;
    }

    static func decoding(der: &Slice[UInt8]) -> MLKEMPublicKey[P] throws CryptoError {
        var (algorithm, encoded) = try KeyEnvelope.readPublicKeyInfo(der);
        try KeyEnvelope.expectBareAlgorithm(algorithm, P.objectIdentifier);
        return MLKEMPublicKey[P](wireBytes: encoded);
    }

    /// The key as SubjectPublicKeyInfo DER.
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.publicKeyInfo(KeyEnvelope.bareAlgorithm(P.objectIdentifier), self.key.bytes)
    }
}
