module crypto.curve25519

import crypto.agreement.(KeyAgreementKey, KeyAgreementPublicKey, SharedSecret)
import crypto.bytes.(ByteValue)
import crypto.der.(DERRepresentable, PrivateKeyRepresentable, DERReader, DER, KeyEnvelope)
import crypto.error.(CryptoError)
import crypto.random.(RandomlyGenerated, randomBytes)
import crypto.secret.(SecretBytes)

/// The X25519 OID 1.3.101.110 (RFC 8410), DER-encoded.
func x25519OID() -> Array[UInt8] { [0x2b, 0x65, 0x6e] }

/// The u coordinate 9 of the Curve25519 base point.
func x25519BasePoint() -> Array[UInt8] {
    var u: [UInt8] = [9];
    while u.count < 32 { u.append(0); }
    u
}

/// An X25519 private key (RFC 7748): 32 random bytes.
///
/// The key is stored as given and clamped when used, as the RFC
/// specifies. The scalar multiplication is a constant-time Montgomery
/// ladder. Like `SymmetricKey`, a private key is not `Hashable` and not
/// formattable; `==` is constant-time, and the bytes are overwritten when
/// the last copy is dropped.
///
/// # Examples
///
/// ```
/// let alice = X25519PrivateKey.random();
/// let bob = X25519PrivateKey.random();
/// let a = try alice.sharedSecret(with: bob.publicKey);
/// let b = try bob.sharedSecret(with: alice.publicKey);
/// // a == b
/// ```
public struct X25519PrivateKey: KeyAgreementKey, ByteValue, Equatable, PrivateKeyRepresentable {
    private var storage: SecretBytes;

    public type PublicKey = X25519PublicKey

    /// Creates a key from 32 bytes. Returns null for any other length.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != 32 { return null; }
        self.storage = SecretBytes(copying: bytes);
    }

    /// A fresh random key.
    public static func random() -> X25519PrivateKey {
        X25519PrivateKey(bytes: randomBytes(count: 32)).expect("32 bytes is a valid key")
    }

    /// The 32 key bytes.
    public var bytes: Array[UInt8] { self.storage.bytes }

    public var publicKey: X25519PublicKey {
        X25519PublicKey(valid: montgomeryLadder(self.storage.bytes, x25519BasePoint()))
    }

    /// X25519 with `peer`'s public key (RFC 7748 §6.1). Throws
    /// `.InvalidKey` if the result is all zero, which happens exactly
    /// when the peer sent a low-order point to force a known secret.
    public func sharedSecret(with peer: X25519PublicKey) -> SharedSecret throws CryptoError {
        let shared = montgomeryLadder(self.storage.bytes, peer.bytes);
        var acc: UInt8 = 0;
        for b in shared { acc = acc | b; }
        if acc == 0 { throw CryptoError.InvalidKey; }
        return .Ok(SharedSecret(unsafeRawBytes: shared));
    }

    /// `"PRIVATE KEY"` (PKCS #8).
    public static var pemLabel: String { "PRIVATE KEY" }

    /// Decodes a PKCS #8 X25519 private key (RFC 8410 §7).
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = X25519PrivateKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.storage = key.storage;
    }

    static func decoding(der: &Slice[UInt8]) -> X25519PrivateKey throws CryptoError {
        var (algorithm, wrapped) = try KeyEnvelope.readPrivateKeyInfo(der);
        try KeyEnvelope.expectBareAlgorithm(algorithm, x25519OID());
        var inner = DERReader(bytes: wrapped);
        let raw = try inner.readOctetString();
        try inner.finish();
        guard let some key = X25519PrivateKey(bytes: raw) else { throw CryptoError.InvalidEncoding; }
        return .Ok(key);
    }

    /// The key as PKCS #8 DER (RFC 8410 §7).
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.privateKeyInfo(KeyEnvelope.bareAlgorithm(x25519OID()), DER.octetString(self.storage.bytes))
    }
}

/// An X25519 public key (RFC 7748): a 32-byte u coordinate.
///
/// Every 32-byte string is accepted, as the RFC requires; a low-order
/// point is caught by `sharedSecret(with:)` instead.
public struct X25519PublicKey: KeyAgreementPublicKey, ByteValue, Equatable, Hashable, DERRepresentable {
    private var storage: Array[UInt8];

    /// Creates a key from 32 bytes. Returns null for any other length.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != 32 { return null; }
        self.storage = bytes.toOwned();
    }

    /// Wraps bytes already known to be 32 long.
    init(valid bytes: Array[UInt8]) {
        self.storage = bytes;
    }

    /// Creates a key from the 32 bytes a peer sent. Throws
    /// `.InvalidEncoding` for any other length.
    public init(wireBytes bytes: &Slice[UInt8]) throws CryptoError {
        if bytes.count != 32 { throw CryptoError.InvalidEncoding; }
        self.storage = bytes.toOwned();
    }

    /// The bytes to send to a peer: the 32 key bytes.
    public var wireBytes: Array[UInt8] { self.storage }

    /// The 32 key bytes.
    public var bytes: Array[UInt8] { self.storage }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.storage.asSlice());
    }

    /// `"PUBLIC KEY"` (X.509 SubjectPublicKeyInfo).
    public static var pemLabel: String { "PUBLIC KEY" }

    /// Decodes a SubjectPublicKeyInfo X25519 key (RFC 8410 §4).
    public init(derRepresentation der: &Slice[UInt8]) throws CryptoError {
        // An init can't `try` before its fields are set, so decode first.
        let decoded = X25519PublicKey.decoding(der);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(key) = decoded else { throw CryptoError.InvalidEncoding; }
        self.storage = key.storage;
    }

    static func decoding(der: &Slice[UInt8]) -> X25519PublicKey throws CryptoError {
        var (algorithm, raw) = try KeyEnvelope.readPublicKeyInfo(der);
        try KeyEnvelope.expectBareAlgorithm(algorithm, x25519OID());
        guard let some key = X25519PublicKey(bytes: raw) else { throw CryptoError.InvalidEncoding; }
        return .Ok(key);
    }

    /// The key as SubjectPublicKeyInfo DER (RFC 8410 §4).
    public var derRepresentation: Array[UInt8] {
        KeyEnvelope.publicKeyInfo(KeyEnvelope.bareAlgorithm(x25519OID()), self.storage)
    }
}
