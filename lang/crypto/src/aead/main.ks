module crypto.aead

import crypto.bytes.(ByteValue)
import crypto.key.(SymmetricKey)
import crypto.error.(CryptoError)
import crypto.random.(RandomlyGenerated, randomBytes)

/// What `AEAD` needs from a cipher's nonce type: a fixed length, and a
/// `random()` whose results are good enough never to repeat.
public protocol AEADNonce: ByteValue, RandomlyGenerated {
    /// The nonce length in bytes.
    static var byteCount: Int64 { get }
}

/// A 12-byte nonce (number used once), the size ChaCha20-Poly1305 and
/// AES-GCM take.
///
/// A nonce must never repeat under one key. Random 12-byte nonces are
/// safe for roughly 2^32 messages per key; past that, or when nonces
/// can't be coordinated, use `XChaCha20Poly1305` and its 24-byte `XNonce`.
///
/// `hexString`, `init(hex:)?` and a constant-time `==` come from `ByteValue`.
public struct Nonce: AEADNonce, Equatable {
    private var storage: Array[UInt8];

    /// Creates a nonce from exactly 12 bytes. Returns null if wrong length.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != 12 { return null; }
        self.storage = bytes.toOwned();
    }

    public static var byteCount: Int64 { 12 }

    /// 12 fresh random bytes.
    public static func random() -> Nonce {
        Nonce(bytes: randomBytes(count: 12)).expect("12 bytes is a valid nonce")
    }

    /// The raw nonce bytes.
    public var bytes: Array[UInt8] { self.storage }
}

/// A 24-byte nonce for `XChaCha20Poly1305`. It is long enough that
/// random nonces never collide in practice, however many messages a key
/// seals.
public struct XNonce: AEADNonce, Equatable {
    private var storage: Array[UInt8];

    /// Creates a nonce from exactly 24 bytes. Returns null if wrong length.
    public init(bytes bytes: &Slice[UInt8])? {
        if bytes.count != 24 { return null; }
        self.storage = bytes.toOwned();
    }

    public static var byteCount: Int64 { 24 }

    /// 24 fresh random bytes.
    public static func random() -> XNonce {
        XNonce(bytes: randomBytes(count: 24)).expect("24 bytes is a valid nonce")
    }

    /// The raw nonce bytes.
    public var bytes: Array[UInt8] { self.storage }
}

/// An authenticated cipher: encryption that also detects tampering, of
/// the message and of associated data sent alongside it in the clear.
///
/// Every cipher here has a 16-byte tag. A conforming type supplies the
/// two primitives, `encrypt` and `decrypt`; `seal` and `open`, which are
/// what callers use, are defined once on the protocol.
///
/// # Examples
///
/// ```
/// let key = ChaCha20Poly1305.randomKey();
/// let sealed = try ChaCha20Poly1305.seal(message, using: key);
/// let message = try ChaCha20Poly1305.open(sealed, using: key);
///
/// // Generic over the cipher
/// func protect[A](data: &Slice[UInt8], key: SymmetricKey) -> Array[UInt8] throws CryptoError where A: AEAD {
///     let sealed = try A.seal(data, using: key);
///     sealed.combined
/// }
/// ```
public protocol AEAD: Copyable {
    /// The nonce type, which fixes the nonce length.
    type Nonce: AEADNonce

    /// The required key length in bytes.
    static var keySize: Int64 { get }

    /// Encrypts `message` and returns the ciphertext and the 16-byte
    /// tag separately. Throws `.InvalidKeySize` for a key of the wrong
    /// length. Prefer `seal`.
    static func encrypt(
        message: &Slice[UInt8],
        using key: SymmetricKey,
        nonce nonce: Nonce,
        authenticating aad: &Slice[UInt8]
    ) -> (Array[UInt8], Array[UInt8]) throws CryptoError

    /// Verifies `tag` over `ciphertext` and `aad`, then decrypts. Throws
    /// `.InvalidKeySize` for a key of the wrong length and
    /// `.AuthenticationFailure` if the tag doesn't match; no plaintext is
    /// released in that case. Prefer `open`.
    static func decrypt(
        ciphertext: &Slice[UInt8],
        tag tag: &Slice[UInt8],
        using key: SymmetricKey,
        nonce nonce: Nonce,
        authenticating aad: &Slice[UInt8]
    ) -> Array[UInt8] throws CryptoError
}

extend AEAD {
    /// The length of the authentication tag in bytes.
    public static var tagSize: Int64 { 16 }

    /// The length of the nonce in bytes.
    public static var nonceSize: Int64 { Nonce.byteCount }

    /// A fresh random key of the length this cipher takes.
    public static func randomKey() -> SymmetricKey { SymmetricKey(bytes: randomBytes(count: Self.keySize)) }

    /// Encrypts `message` under a fresh random nonce, and authenticates
    /// (without encrypting) `aad` when given. Throws `.InvalidKeySize`
    /// unless the key is `keySize` bytes.
    public static func seal(
        message: &Slice[UInt8],
        using key: SymmetricKey,
        authenticating aad: &Slice[UInt8] = Array[UInt8]()
    ) -> SealedBox[Self] throws CryptoError {
        // A default argument can't name the associated `Nonce` type yet,
        // so the random nonce is drawn here instead of in the signature.
        let nonce = Nonce.random();
        let (ciphertext, tag) = try Self.encrypt(message, using: key, nonce: nonce, authenticating: aad);
        return .Ok(SealedBox[Self](sealed: nonce, ciphertext: ciphertext, tag: tag));
    }

    /// Encrypts `message` under a nonce the caller chose, for protocols
    /// that dictate it. The nonce must never repeat under the same key.
    public static func seal(
        message: &Slice[UInt8],
        using key: SymmetricKey,
        nonce nonce: Nonce,
        authenticating aad: &Slice[UInt8] = Array[UInt8]()
    ) -> SealedBox[Self] throws CryptoError {
        let (ciphertext, tag) = try Self.encrypt(message, using: key, nonce: nonce, authenticating: aad);
        return .Ok(SealedBox[Self](sealed: nonce, ciphertext: ciphertext, tag: tag));
    }

    /// Decrypts and verifies `box` and `aad` (empty unless given). Throws
    /// `.InvalidKeySize` unless the key is `keySize` bytes, and
    /// `.AuthenticationFailure` if the tag doesn't match.
    public static func open(
        box: SealedBox[Self],
        using key: SymmetricKey,
        authenticating aad: &Slice[UInt8] = Array[UInt8]()
    ) -> Array[UInt8] throws CryptoError {
        return Self.decrypt(box.ciphertext, tag: box.tag, using: key, nonce: box.nonce, authenticating: aad);
    }
}

/// The output of sealing a message with cipher `A`: the nonce, the
/// ciphertext and the authentication tag.
///
/// The cipher is part of the type, so a box sealed with one cipher can't
/// be handed to another's `open`. The tag is always exactly 16 bytes:
/// the fields are read-only and every initializer checks the length, so
/// `open` can rely on it.
public struct SealedBox[A] where A: AEAD {
    private var nonceStorage: A.Nonce;
    private var ciphertextStorage: Array[UInt8];
    private var tagStorage: Array[UInt8];

    /// Creates a box from its parts. Returns null if `tag` is not 16 bytes.
    public init(nonce nonce: A.Nonce, ciphertext ciphertext: &Slice[UInt8], tag tag: &Slice[UInt8])? {
        if tag.count != 16 { return null; }
        self.nonceStorage = nonce;
        self.ciphertextStorage = ciphertext.toOwned();
        self.tagStorage = tag.toOwned();
    }

    /// Reconstructs from combined bytes (nonce ‖ ciphertext ‖ tag).
    /// Returns null if too short to hold a nonce and a tag.
    public init(combined combined: &Slice[UInt8])? {
        let nonceCount = A.Nonce.byteCount;
        if combined.count < nonceCount + 16 { return null; }
        guard let some nonce = A.Nonce(bytes: combined(0..<nonceCount)) else { return null; }
        let tagStart = combined.count - 16;
        self.nonceStorage = nonce;
        self.ciphertextStorage = combined(nonceCount..<tagStart).toOwned();
        self.tagStorage = combined(tagStart..<combined.count).toOwned();
    }

    /// Builds a box from a tag `seal` just computed, which is 16 bytes
    /// by construction.
    init(sealed nonce: A.Nonce, ciphertext ciphertext: Array[UInt8], tag tag: Array[UInt8]) {
        self.nonceStorage = nonce;
        self.ciphertextStorage = ciphertext;
        self.tagStorage = tag;
    }

    /// The nonce the message was sealed with.
    public var nonce: A.Nonce { self.nonceStorage }

    /// The encrypted message.
    public var ciphertext: Array[UInt8] { self.ciphertextStorage }

    /// The 16-byte authentication tag.
    public var tag: Array[UInt8] { self.tagStorage }

    /// Serialized form: nonce ‖ ciphertext ‖ tag.
    public var combined: Array[UInt8] {
        var result: [UInt8] = [];
        result.append(contentsOf: self.nonceStorage.bytes);
        result.append(contentsOf: self.ciphertextStorage);
        result.append(contentsOf: self.tagStorage);
        return result;
    }
}

/// Constant-time check of a received 16-byte tag against the computed one.
func tagsMatch(received: &Slice[UInt8], computed: Array[UInt8]) -> Bool {
    if received.count != 16 or computed.count != 16 { return false; }
    var diff: UInt8 = 0;
    for i in 0..<16 { diff = diff | (received(i) ^ computed(i)); }
    diff == 0
}

/// Checks the key size and that the message fits the cipher's counter,
/// which would otherwise start again and encrypt with the same key stream.
func checkSizes(key: SymmetricKey, keySize: Int64, count: Int64, limit: Int64) -> () throws CryptoError {
    if key.count != keySize { throw CryptoError.InvalidKeySize; }
    if count > limit { throw CryptoError.InvalidLength; }
    return .Ok(());
}
