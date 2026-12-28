module crypto.mldsa

import crypto.bytes.(ByteValue, constantTimeEquals)
import crypto.der.(DERRepresentable, PrivateKeyRepresentable, KeyEnvelope)
import crypto.error.(CryptoError)
import crypto.random.(RandomlyGenerated, randomBytes)
import crypto.secret.(SecretBytes)
import crypto.signature.(Signature, SigningKey, VerifyingKey)

/// The message hash μ (algorithms 2 and 3): the key's digest, then the
/// context and the message.
func representative(digest: Array[UInt8], context: &Slice[UInt8], message: &Slice[UInt8]) -> Array[UInt8] {
    let header: [UInt8] = [0, UInt8(truncating: context.count)];
    hashed([digest, header, context.toOwned(), message.toOwned()], 64)
}

/// An ML-DSA private key (FIPS 204): a 32-byte seed. ML-DSA is the standard
/// signature that a quantum computer isn't known to break.
///
/// Its public keys and signatures take thousands of bytes, where Ed25519
/// takes 32 and 64. A signature only has to withstand the computers of the
/// time it is checked in, so unlike with encryption there is no hurry,
/// except for keys that have to last for decades.
///
/// Two signatures of the same message differ. Like `SymmetricKey` a private
/// key isn't formattable, `==` is constant-time, and the secrets are
/// overwritten when the last copy is dropped.
///
/// # Examples
///
/// ```
/// let key = MLDSAPrivateKey[MLDSA65].random();
/// let signature = key.signature(for: message);
/// let ok = key.publicKey.isValidSignature(signature, for: message);
/// ```
public struct MLDSAPrivateKey[P]: SigningKey, ByteValue, RandomlyGenerated, Equatable, PrivateKeyRepresentable where P: MLDSAParameters {
    private var seed: SecretBytes;
    private var material: SigningMaterial[P];
    private var verificationKey: VerificationKey[P];

    public type PublicKey = MLDSAPublicKey[P]

    /// Creates a key from its 32-byte seed. Returns null for any other
    /// length.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != 32 { return null; }
        let (material, publicKey) = SigningMaterial[P].generate(bytes);
        self.seed = SecretBytes(copying: bytes);
        self.verificationKey = VerificationKey[P](encoded: publicKey, matrix: material.matrix);
        self.material = material;
    }

    /// A fresh key from a random seed.
    public static func random() -> MLDSAPrivateKey[P] {
        MLDSAPrivateKey[P](bytes: randomBytes(count: 32)).expect("32 bytes is a valid seed")
    }

    /// The 32-byte seed.
    public var bytes: Array[UInt8] { self.seed.bytes }

    public var publicKey: MLDSAPublicKey[P] { MLDSAPublicKey[P](key: self.verificationKey) }

    /// Signs `message`, with an empty context.
    public func signature(for message: &Slice[UInt8]) -> Signature { self.signature(message, Array[UInt8]()) }

    /// Signs `message` for the use named by `context`, which the verifier
    /// has to name as well. It keeps a signature made for one purpose from
    /// being accepted for another. Throws `.InvalidLength` if it is longer
    /// than 255 bytes.
    public func signature(for message: &Slice[UInt8], context context: &Slice[UInt8]) -> Signature throws CryptoError {
        if context.count > 255 { throw CryptoError.InvalidLength; }
        return .Ok(self.signature(message, context));
    }

    private func signature(message: &Slice[UInt8], context: &Slice[UInt8]) -> Signature {
        let hash = representative(self.verificationKey.digest, context, message);
        Signature(bytes: self.material.sign(hash, randomBytes(count: 32)))
    }

    /// `"PRIVATE KEY"` (PKCS #8).
    public static var pemLabel: String { "PRIVATE KEY" }

    /// Decodes a PKCS #8 ML-DSA private key (RFC 9881 §6). Throws
    /// `.UnsupportedAlgorithm` if it holds only the expanded key, and
    /// `.InvalidKey` if it holds one that the seed doesn't make.
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = MLDSAPrivateKey[P].decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.seed = key.seed;
        self.material = key.material;
        self.verificationKey = key.verificationKey;
    }

    static func decoding(der: &Slice[UInt8]) -> MLDSAPrivateKey[P] throws CryptoError {
        var (algorithm, wrapped) = try KeyEnvelope.readPrivateKeyInfo(der);
        try KeyEnvelope.expectBareAlgorithm(algorithm, P.objectIdentifier);
        let (seed, expanded) = try KeyEnvelope.readSeed(wrapped);
        guard let some key = MLDSAPrivateKey[P](bytes: seed) else { throw CryptoError.InvalidEncoding; }
        if let some bytes = expanded {
            if not constantTimeEquals(bytes, key.material.bytes.bytes) { throw CryptoError.InvalidKey; }
        }
        return .Ok(key);
    }

    /// The key as PKCS #8 DER, with only the seed.
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.privateKeyInfo(KeyEnvelope.bareAlgorithm(P.objectIdentifier), KeyEnvelope.seedElement(self.seed.bytes))
    }
}

/// An ML-DSA public key (FIPS 204): 1,312 bytes for `MLDSA44`, 1,952 for
/// `MLDSA65`, 2,592 for `MLDSA87`.
public struct MLDSAPublicKey[P]: VerifyingKey, ByteValue, Equatable, Hashable, DERRepresentable where P: MLDSAParameters {
    private var key: VerificationKey[P];

    /// Creates a key from its encoding. Returns null for any other length.
    public init(bytes bytes: &Slice[UInt8])? {
        guard let some key = VerificationKey[P](bytes: bytes) else { return null; }
        self.key = key;
    }

    init(key key: VerificationKey[P]) { self.key = key; }

    /// The encoded key.
    public var bytes: Array[UInt8] { self.key.bytes }

    /// Whether `signature` is this key's signature over `message`, made
    /// without a context.
    public func isValidSignature(signature: Signature, for message: &Slice[UInt8]) -> Bool {
        self.isValidSignature(signature, for: message, context: Array[UInt8]())
    }

    /// Whether `signature` is this key's signature over `message` for the
    /// use named by `context`.
    public func isValidSignature(signature: Signature, for message: &Slice[UInt8], context context: &Slice[UInt8]) -> Bool {
        if context.count > 255 { return false; }
        self.key.verify(signature.bytes, representative(self.key.digest, context, message))
    }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.key.bytes.asSlice());
    }

    /// `"PUBLIC KEY"` (X.509 SubjectPublicKeyInfo).
    public static var pemLabel: String { "PUBLIC KEY" }

    /// Decodes a SubjectPublicKeyInfo ML-DSA key (RFC 9881 §4).
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        let decoded = MLDSAPublicKey[P].decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.key = key.key;
    }

    static func decoding(der: &Slice[UInt8]) -> MLDSAPublicKey[P] throws CryptoError {
        var (algorithm, encoded) = try KeyEnvelope.readPublicKeyInfo(der);
        try KeyEnvelope.expectBareAlgorithm(algorithm, P.objectIdentifier);
        guard let some key = MLDSAPublicKey[P](bytes: encoded) else { throw CryptoError.InvalidEncoding; }
        return .Ok(key);
    }

    /// The key as SubjectPublicKeyInfo DER.
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.publicKeyInfo(KeyEnvelope.bareAlgorithm(P.objectIdentifier), self.key.bytes)
    }
}
