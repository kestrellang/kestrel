module crypto.aead

import crypto.bytes.(ByteValue)
import crypto.key.(SymmetricKey)
import crypto.error.(CryptoError)
import crypto.random.(RandomByteValue)

/// A 12-byte nonce (number used once), the size ChaCha20-Poly1305 and
/// AES-GCM take.
///
/// A nonce must never repeat under one key. Random 12-byte nonces are
/// safe for roughly 2^32 messages per key; past that, or when nonces
/// can't be coordinated, use `XChaCha20Poly1305` and its 24-byte `XNonce`.
///
/// `hexString`, `init(hex:)?` and a constant-time `==` come from `ByteValue`.
public struct Nonce: ByteValue, RandomByteValue, Equatable {
    private var storage: Array[UInt8];

    /// Creates a nonce from exactly 12 bytes. Returns null if wrong length.
    public init(bytes bytes: Array[UInt8])? {
        if bytes.count != 12 { return null; }
        self.storage = bytes;
    }

    /// `Nonce.random()` makes the required 12 bytes.
    public static var randomCount: Int64 { 12 }

    /// The raw nonce bytes.
    public var bytes: Array[UInt8] { self.storage }
}

/// A 24-byte nonce for `XChaCha20Poly1305`. It is long enough that
/// random nonces never collide in practice, however many messages a key
/// seals.
public struct XNonce: ByteValue, RandomByteValue, Equatable {
    private var storage: Array[UInt8];

    /// Creates a nonce from exactly 24 bytes. Returns null if wrong length.
    public init(bytes bytes: Array[UInt8])? {
        if bytes.count != 24 { return null; }
        self.storage = bytes;
    }

    /// `XNonce.random()` makes the required 24 bytes.
    public static var randomCount: Int64 { 24 }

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
/// let key = SymmetricKey.random();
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
    type Nonce: RandomByteValue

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
    public init(nonce nonce: A.Nonce, ciphertext ciphertext: Array[UInt8], tag tag: Array[UInt8])? {
        if tag.count != 16 { return null; }
        self.nonceStorage = nonce;
        self.ciphertextStorage = ciphertext;
        self.tagStorage = tag;
    }

    /// Reconstructs from combined bytes (nonce ‖ ciphertext ‖ tag).
    /// Returns null if too short to hold a nonce and a tag.
    public init(combined combined: Array[UInt8])? {
        let nonceCount = A.Nonce.randomCount;
        if combined.count < nonceCount + 16 { return null; }
        var nonceBytes: [UInt8] = [];
        nonceBytes.append(contentsOf: combined(0..<nonceCount));
        guard let some nonce = A.Nonce(bytes: nonceBytes) else { return null; }
        let tagStart = combined.count - 16;
        var ciphertext: [UInt8] = [];
        ciphertext.append(contentsOf: combined(nonceCount..<tagStart));
        var tag: [UInt8] = [];
        tag.append(contentsOf: combined(tagStart..));
        self.nonceStorage = nonce;
        self.ciphertextStorage = ciphertext;
        self.tagStorage = tag;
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
