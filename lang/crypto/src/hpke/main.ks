module crypto.hpke

import crypto.aead.(AEAD, AEADNonce, AES128GCM, AES256GCM, ChaCha20Poly1305)
import crypto.agreement.(KeyAgreementKey, KeyAgreementPublicKey)
import crypto.bytes.(ByteValue)
import crypto.curve25519.(X25519PrivateKey)
import crypto.digest.(Digest, SHA256, SHA384, SHA512)
import crypto.ec.(ECPrivateKey, NISTCurve)
import crypto.error.(CryptoError)
import crypto.kdf.(HKDF)
import crypto.key.(SymmetricKey)
import crypto.random.(RandomlyGenerated)

/// A private key that `HPKE` can decrypt with: `X25519PrivateKey`, or
/// `ECPrivateKey` on any of the curves. The key type fixes the whole key
/// encapsulation mechanism (DHKEM, RFC 9180 §4.1), its hash included.
public protocol HPKEKey: KeyAgreementKey {
    /// The hash the encapsulation derives its secret with.
    type KEMDigest: Digest

    /// The mechanism's number in the IANA registry (RFC 9180 §7.1).
    static var kemIdentifier: UInt16 { get }

    /// The size of an encapsulated key, which is a public key's wire form.
    static var encapsulatedKeySize: Int64 { get }
}

extend X25519PrivateKey: HPKEKey {
    public type KEMDigest = SHA256
    public static var kemIdentifier: UInt16 { 0x0020 }
    public static var encapsulatedKeySize: Int64 { 32 }
}

extend ECPrivateKey[C]: HPKEKey {
    public type KEMDigest = C.KEMDigest
    public static var kemIdentifier: UInt16 { C.kemIdentifier }
    public static var encapsulatedKeySize: Int64 { 1 + 2 * C.coordinateSize }
}

/// A hash `HPKE` can run HKDF with: `SHA256`, `SHA384` or `SHA512`.
public protocol HPKEDigest: Digest {
    /// HKDF's number with this hash in the IANA registry (RFC 9180 §7.2).
    static var kdfIdentifier: UInt16 { get }
}

extend SHA256: HPKEDigest { public static var kdfIdentifier: UInt16 { 0x0001 } }
extend SHA384: HPKEDigest { public static var kdfIdentifier: UInt16 { 0x0002 } }
extend SHA512: HPKEDigest { public static var kdfIdentifier: UInt16 { 0x0003 } }

/// A cipher `HPKE` has a number for: `AES128GCM`, `AES256GCM` or
/// `ChaCha20Poly1305`.
public protocol HPKECipher: AEAD {
    /// The cipher's number in the IANA registry (RFC 9180 §7.3).
    static var aeadIdentifier: UInt16 { get }
}

extend AES128GCM: HPKECipher { public static var aeadIdentifier: UInt16 { 0x0001 } }
extend AES256GCM: HPKECipher { public static var aeadIdentifier: UInt16 { 0x0002 } }
extend ChaCha20Poly1305: HPKECipher { public static var aeadIdentifier: UInt16 { 0x0003 } }

/// Hybrid public key encryption (RFC 9180): encrypts a message of any
/// length to the holder of a private key, with nothing agreed beforehand.
///
/// The three type arguments are the cipher suite: the recipient's private
/// key type, the hash for HKDF and the cipher. Without a reason to choose
/// otherwise, use `HPKE[X25519PrivateKey, SHA256, ChaCha20Poly1305]`.
///
/// It does not say who sent the message: anyone with the public key can
/// make one. Sign it as well if that matters. And whoever learns the
/// private key later can read everything ever sent to it.
///
/// `seal` and `open` handle one message. For several to the same
/// recipient, `HPKESender` and `HPKERecipient` set up once.
///
/// # Examples
///
/// ```
/// let key = X25519PrivateKey.random();   // publish key.publicKey.wireBytes
///
/// let sealed = try HPKE[X25519PrivateKey, SHA256, ChaCha20Poly1305].seal(
///     message, to: key.publicKey, info: "mail v1".bytes);
/// let message = try HPKE[X25519PrivateKey, SHA256, ChaCha20Poly1305].open(
///     sealed, with: key, info: "mail v1".bytes);
/// ```
public struct HPKE[K, H, A] where K: HPKEKey, H: HPKEDigest, A: HPKECipher {
    /// Encrypts `message` to `recipient` and returns the encapsulated key
    /// followed by the ciphertext. `info` names the application and
    /// `aad` is data to authenticate along with the message; neither is
    /// included, and `open` needs the same. Throws `.InvalidKey` for a
    /// degenerate public key.
    public static func seal(
        message: &Slice[UInt8],
        to recipient: K.PublicKey,
        info info: &Slice[UInt8] = Array[UInt8](),
        authenticating aad: &Slice[UInt8] = Array[UInt8]()
    ) -> Array[UInt8] throws CryptoError {
        var sender = try HPKESender[K, H, A](to: recipient, info: info);
        var out = sender.encapsulatedKey;
        out.append(contentsOf: try sender.seal(message, authenticating: aad));
        return .Ok(out);
    }

    /// Decrypts what `seal` returned. Throws `.InvalidEncoding` if it is
    /// too short or doesn't start with a public key, and
    /// `.AuthenticationFailure` if the message, the key, `info` or `aad`
    /// is not the right one.
    public static func open(
        sealed: &Slice[UInt8],
        with key: K,
        info info: &Slice[UInt8] = Array[UInt8](),
        authenticating aad: &Slice[UInt8] = Array[UInt8]()
    ) -> Array[UInt8] throws CryptoError {
        let size = K.encapsulatedKeySize;
        if sealed.count < size + A.tagSize { throw CryptoError.InvalidEncoding; }
        var recipient = try HPKERecipient[K, H, A](encapsulatedKey: sealed(0..<size), key: key, info: info);
        return recipient.open(sealed(size..<sealed.count), authenticating: aad);
    }
}

/// A secret both sides already share, mixed into the key schedule (RFC
/// 9180 §5.1.2). The recipient then knows that the sender has it too, and
/// the messages stay safe even if the key agreement is broken one day.
public struct HPKEPreSharedKey {
    var key: SymmetricKey
    var identifier: Array[UInt8]

    /// Creates one from a secret of at least 32 bytes and the name both
    /// sides know it by. Returns null if the key is shorter or the name is
    /// empty.
    public init(key key: SymmetricKey, identifier identifier: &Slice[UInt8])? {
        if key.count < 32 or identifier.count == 0 { return null; }
        self.key = key;
        self.identifier = identifier.toOwned();
    }
}

/// The sending half of an HPKE conversation: encrypts any number of
/// messages to one recipient, who must open them in the same order.
///
/// It can't be copied: two copies would encrypt different messages under
/// the same nonces.
///
/// # Examples
///
/// ```
/// var sender = try HPKESender[X25519PrivateKey, SHA256, AES128GCM](to: theirKey, info: "chat v1".bytes);
/// send(sender.encapsulatedKey);
/// send(try sender.seal("first".bytes));
/// send(try sender.seal("second".bytes));
/// ```
public struct HPKESender[K, H, A]: not Copyable where K: HPKEKey, K: Copyable, H: HPKEDigest, H: Copyable, A: HPKECipher {
    private var context: HPKEContext[H, A];
    private var encapsulated: Array[UInt8];

    /// Sets up a conversation with the holder of `recipient`'s private
    /// key. Throws `.InvalidKey` for a degenerate public key.
    public init(
        to recipient: K.PublicKey,
        info info: &Slice[UInt8] = Array[UInt8](),
        preSharedKey preSharedKey: HPKEPreSharedKey? = null
    ) throws CryptoError {
        let made = encapsulating[K, H, A](K.random(), recipient, info, preSharedKey);
        if let .Err(error) = made { throw error; }
        guard let .Ok(parts) = made else { throw CryptoError.InvalidKey; }
        self.context = parts.0;
        self.encapsulated = parts.1;
    }

    /// Sets up with a caller-supplied ephemeral key. Internal: a known
    /// ephemeral key is for reproducing test vectors.
    init(ephemeral ephemeral: K, to recipient: K.PublicKey, info info: &Slice[UInt8], preSharedKey preSharedKey: HPKEPreSharedKey?) throws CryptoError {
        let made = encapsulating[K, H, A](ephemeral, recipient, info, preSharedKey);
        if let .Err(error) = made { throw error; }
        guard let .Ok(parts) = made else { throw CryptoError.InvalidKey; }
        self.context = parts.0;
        self.encapsulated = parts.1;
    }

    /// The bytes the recipient needs to set up its half, sent once, in the
    /// clear.
    public var encapsulatedKey: Array[UInt8] { self.encapsulated }

    /// Encrypts the next message, authenticating `aad` along with it.
    public mutating func seal(message: &Slice[UInt8], authenticating aad: &Slice[UInt8] = Array[UInt8]()) -> Array[UInt8] throws CryptoError {
        self.context.seal(message, aad)
    }

    /// Derives a secret of `length` bytes that the recipient can derive as
    /// well, for a use named by `context` (RFC 9180 §5.3). Throws
    /// `.InvalidLength` if `length` is over 255 times the hash size.
    public func exportSecret(context context: &Slice[UInt8], length length: Int64) -> SymmetricKey throws CryptoError {
        self.context.exportSecret(context, length)
    }
}

/// The receiving half of an HPKE conversation. See `HPKESender`.
///
/// # Examples
///
/// ```
/// var recipient = try HPKERecipient[X25519PrivateKey, SHA256, AES128GCM](
///     encapsulatedKey: receive(), key: myKey, info: "chat v1".bytes);
/// let first = try recipient.open(receive());
/// ```
public struct HPKERecipient[K, H, A]: not Copyable where K: HPKEKey, K: Copyable, H: HPKEDigest, H: Copyable, A: HPKECipher {
    private var context: HPKEContext[H, A];

    /// Sets up the half that matches the sender's `encapsulatedKey`.
    /// Throws `.InvalidEncoding` or `.InvalidKey` if that isn't a usable
    /// public key. A wrong `info` or pre-shared key only shows when a
    /// message fails to open.
    public init(
        encapsulatedKey encapsulatedKey: &Slice[UInt8],
        key key: K,
        info info: &Slice[UInt8] = Array[UInt8](),
        preSharedKey preSharedKey: HPKEPreSharedKey? = null
    ) throws CryptoError {
        let made = decapsulating[K, H, A](encapsulatedKey, key, info, preSharedKey);
        if let .Err(error) = made { throw error; }
        guard let .Ok(context) = made else { throw CryptoError.InvalidKey; }
        self.context = context;
    }

    /// Decrypts the next message. Throws `.AuthenticationFailure` if it
    /// isn't the next one, was altered, or has other `aad`; the same
    /// message is then still the next one expected.
    public mutating func open(ciphertext: &Slice[UInt8], authenticating aad: &Slice[UInt8] = Array[UInt8]()) -> Array[UInt8] throws CryptoError {
        self.context.open(ciphertext, aad)
    }

    /// Derives the secret that the sender's `exportSecret` returns for the
    /// same arguments.
    public func exportSecret(context context: &Slice[UInt8], length length: Int64) -> SymmetricKey throws CryptoError {
        self.context.exportSecret(context, length)
    }
}

/// `value` as two big-endian bytes, I2OSP(value, 2).
func twoBytes(value: UInt16) -> Array[UInt8] { value.toBytesBigEndian() }

/// HKDF with HPKE's domain separation (RFC 9180 §4): every input is
/// prefixed with the version, the suite and a label.
struct LabeledHKDF[H] where H: Digest {
    var suite: Array[UInt8]

    func extract(salt: &Slice[UInt8], label: String, ikm: &Slice[UInt8]) -> SymmetricKey {
        var labeled = "HPKE-v1".toBytes();
        labeled.append(contentsOf: self.suite);
        labeled.append(contentsOf: label.bytes);
        labeled.append(contentsOf: ikm);
        HKDF[H].extract(SymmetricKey(bytes: labeled), salt: salt)
    }

    func expand(prk: SymmetricKey, label: String, info: &Slice[UInt8], length: Int64) -> SymmetricKey throws CryptoError {
        var labeled = twoBytes(UInt16(truncating: length));
        labeled.append(contentsOf: "HPKE-v1".bytes);
        labeled.append(contentsOf: self.suite);
        labeled.append(contentsOf: label.bytes);
        labeled.append(contentsOf: info);
        return HKDF[H].expand(prk, length: length, info: labeled);
    }
}

/// DHKEM's Encap (RFC 9180 §4.1), then the key schedule.
func encapsulating[K, H, A](
    ephemeral: K, recipient: K.PublicKey, info: &Slice[UInt8], preSharedKey: HPKEPreSharedKey?
) -> (HPKEContext[H, A], Array[UInt8]) throws CryptoError where K: HPKEKey, H: HPKEDigest, A: HPKECipher {
    let encapsulated = ephemeral.publicKey.wireBytes;
    let agreed = try ephemeral.sharedSecret(with: recipient);
    let secret = try kemSecret[K](agreed.unsafeRawBytes, encapsulated, recipient.wireBytes);
    return .Ok((try keySchedule[K, H, A](secret, info, preSharedKey), encapsulated));
}

/// DHKEM's Decap (RFC 9180 §4.1), then the key schedule.
func decapsulating[K, H, A](
    encapsulated: &Slice[UInt8], key: K, info: &Slice[UInt8], preSharedKey: HPKEPreSharedKey?
) -> HPKEContext[H, A] throws CryptoError where K: HPKEKey, H: HPKEDigest, A: HPKECipher {
    let peer = try K.PublicKey(wireBytes: encapsulated);
    let agreed = try key.sharedSecret(with: peer);
    let secret = try kemSecret[K](agreed.unsafeRawBytes, encapsulated, key.publicKey.wireBytes);
    return keySchedule[K, H, A](secret, info, preSharedKey);
}

/// ExtractAndExpand (RFC 9180 §4.1): the KEM's shared secret.
func kemSecret[K](agreed: Array[UInt8], encapsulated: &Slice[UInt8], recipient: Array[UInt8]) -> SymmetricKey throws CryptoError where K: HPKEKey {
    var suite = "KEM".toBytes();
    suite.append(contentsOf: twoBytes(K.kemIdentifier));
    let kdf = LabeledHKDF[K.KEMDigest](suite: suite);
    var context = encapsulated.toOwned();
    context.append(contentsOf: recipient);
    let prk = kdf.extract(Array[UInt8](), "eae_prk", agreed);
    return kdf.expand(prk, "shared_secret", context, K.KEMDigest.digestSize);
}

/// KeySchedule (RFC 9180 §5.1).
func keySchedule[K, H, A](
    secret: SymmetricKey, info: &Slice[UInt8], preSharedKey: HPKEPreSharedKey?
) -> HPKEContext[H, A] throws CryptoError where K: HPKEKey, H: HPKEDigest, A: HPKECipher {
    var suite = "HPKE".toBytes();
    suite.append(contentsOf: twoBytes(K.kemIdentifier));
    suite.append(contentsOf: twoBytes(H.kdfIdentifier));
    suite.append(contentsOf: twoBytes(A.aeadIdentifier));
    let kdf = LabeledHKDF[H](suite: suite);

    var mode: UInt8 = 0;
    var psk: [UInt8] = [];
    var pskIdentifier: [UInt8] = [];
    if let some shared = preSharedKey {
        mode = 1;
        psk = shared.key.bytes;
        pskIdentifier = shared.identifier;
    }

    let empty = Array[UInt8]();
    var context: [UInt8] = [mode];
    context.append(contentsOf: kdf.extract(empty, "psk_id_hash", pskIdentifier).bytes);
    context.append(contentsOf: kdf.extract(empty, "info_hash", info).bytes);
    let prk = kdf.extract(secret.bytes, "secret", psk);
    let baseNonce = try kdf.expand(prk, "base_nonce", context, A.nonceSize);
    return .Ok(HPKEContext[H, A](
        kdf: kdf,
        key: try kdf.expand(prk, "key", context, A.keySize),
        baseNonce: baseNonce.bytes,
        exporterSecret: try kdf.expand(prk, "exp", context, H.digestSize),
        sequence: 0
    ));
}

/// An encryption context (RFC 9180 §5.2), the same on both sides.
struct HPKEContext[H, A] where H: HPKEDigest, A: HPKECipher {
    var kdf: LabeledHKDF[H]
    var key: SymmetricKey
    var baseNonce: Array[UInt8]
    var exporterSecret: SymmetricKey
    var sequence: UInt64

    /// The base nonce xored with the message number.
    func nonce() -> A.Nonce {
        var bytes = self.baseNonce;
        let number = self.sequence.toBytesBigEndian();
        let offset = bytes.count - 8;
        for i in 0..<8 { bytes(offset + i) = bytes(offset + i) ^ number(i); }
        A.Nonce(bytes: bytes).expect("the base nonce has the cipher's size")
    }

    mutating func seal(message: &Slice[UInt8], aad: &Slice[UInt8]) -> Array[UInt8] throws CryptoError {
        let (ciphertext, tag) = try A.encrypt(message, using: self.key, nonce: self.nonce(), authenticating: aad);
        self.sequence += 1;
        var out = ciphertext;
        out.append(contentsOf: tag);
        return .Ok(out);
    }

    mutating func open(ciphertext: &Slice[UInt8], aad: &Slice[UInt8]) -> Array[UInt8] throws CryptoError {
        if ciphertext.count < A.tagSize { throw CryptoError.AuthenticationFailure; }
        let end = ciphertext.count - A.tagSize;
        let message = try A.decrypt(
            ciphertext(0..<end), tag: ciphertext(end..<ciphertext.count), using: self.key, nonce: self.nonce(), authenticating: aad);
        self.sequence += 1;
        return .Ok(message);
    }

    func exportSecret(context: &Slice[UInt8], length: Int64) -> SymmetricKey throws CryptoError {
        // Checked here because the label encodes the length in two bytes.
        if length < 0 or length > 255 * H.digestSize { throw CryptoError.InvalidLength; }
        return self.kdf.expand(self.exporterSecret, "sec", context, length);
    }
}
