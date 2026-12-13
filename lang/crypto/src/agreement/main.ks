module crypto.agreement

import crypto.bytes.(constantTimeEquals)
import crypto.error.(CryptoError)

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
/// (JWE's Concat KDF, for one). `==` is constant-time.
public struct SharedSecret: Equatable {
    private var storage: Array[UInt8];

    /// Wraps the output of an agreement function.
    public init(unsafeRawBytes bytes: Array[UInt8]) {
        self.storage = bytes;
    }

    /// The raw agreement output. Feed it to a KDF; never use it as a key
    /// directly.
    public var unsafeRawBytes: Array[UInt8] { self.storage }

    public func isEqual(to other: SharedSecret) -> Bool {
        constantTimeEquals(self.storage, other.storage)
    }
}

/// A private key that can agree on a shared secret with the holder of
/// another key pair (Diffie-Hellman).
///
/// # Examples
///
/// ```
/// let mine = X25519PrivateKey.random();
/// // … exchange public keys …
/// let secret = try mine.sharedSecret(with: theirPublicKey);
/// let key = try HKDF[SHA256].deriveKey(from: secret, length: 32, info: "app v1".asByteSlice());
/// ```
public protocol KeyAgreementKey {
    /// The matching public key type, which is also what the peer sends.
    type PublicKey

    /// The public key to send to the peer.
    var publicKey: PublicKey { get }

    /// The secret shared with the holder of `peer`'s private key.
    /// Throws `.InvalidKey` when the peer's key forces a degenerate
    /// result, which only a malicious or broken peer sends.
    func sharedSecret(with peer: PublicKey) -> SharedSecret throws CryptoError
}
