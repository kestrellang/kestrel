module crypto.agreement

import crypto.bytes.(constantTimeEquals)
import crypto.error.(CryptoError)
import crypto.random.(RandomlyGenerated)
import crypto.secret.(SecretBytes)

/// The result of a key agreement: bytes both sides computed and nobody
/// else can.
///
/// A shared secret is not a key. It is a curve coordinate, not uniform
/// random bytes, and the same two key pairs always produce the same one.
/// Turn it into keys with a KDF:
/// `HKDF[SHA256].deriveKey(from: secret, length: 32, salt: …, info: …)`.
///
/// It has no `bytes`, `hexString` or formatting on purpose.
/// `unsafeRawBytes` exists for standards that prescribe a different KDF
/// (JWE's Concat KDF, for one). `==` is constant-time, and the bytes are
/// overwritten when the last copy is dropped.
public struct SharedSecret: Equatable {
    private var storage: SecretBytes;

    /// Wraps the output of an agreement function.
    public init(unsafeRawBytes bytes: &Slice[UInt8]) {
        self.storage = SecretBytes(copying: bytes);
    }

    /// The raw agreement output. Feed it to a KDF; never use it as a key
    /// directly.
    public var unsafeRawBytes: Array[UInt8] { self.storage.bytes }

    public func isEqual(to other: SharedSecret) -> Bool {
        constantTimeEquals(self.storage.bytes, other.storage.bytes)
    }
}

/// A public key that travels to the other side of a key agreement.
///
/// `wireBytes` is the encoding protocols put on the wire: 32 bytes for
/// X25519, the uncompressed point for the NIST curves.
public protocol KeyAgreementPublicKey {
    /// Creates a key from the bytes a peer sent. Throws
    /// `.InvalidEncoding` or `.InvalidKey` if they aren't a usable key.
    init(wireBytes bytes: &Slice[UInt8]) throws CryptoError

    /// The bytes to send to the peer.
    var wireBytes: Array[UInt8] { get }
}

/// A private key that can agree on a shared secret with the holder of
/// another key pair (Diffie-Hellman).
///
/// # Examples
///
/// ```
/// let mine = X25519PrivateKey.random();
/// send(mine.publicKey.wireBytes);
/// let theirPublicKey = try X25519PublicKey(wireBytes: receive());
/// let secret = try mine.sharedSecret(with: theirPublicKey);
/// let key = try HKDF[SHA256].deriveKey(from: secret, length: 32, info: "app v1".bytes);
/// ```
public protocol KeyAgreementKey: RandomlyGenerated {
    /// The matching public key type, which is also what the peer sends.
    type PublicKey: KeyAgreementPublicKey

    /// The public key to send to the peer.
    var publicKey: PublicKey { get }

    /// The secret shared with the holder of `peer`'s private key.
    /// Throws `.InvalidKey` when the peer's key forces a degenerate
    /// result, which only a malicious or broken peer sends.
    func sharedSecret(with peer: PublicKey) -> SharedSecret throws CryptoError
}
