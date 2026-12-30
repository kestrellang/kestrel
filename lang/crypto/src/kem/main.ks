module crypto.kem

import crypto.error.(CryptoError)
import crypto.key.(SymmetricKey)
import crypto.random.(RandomlyGenerated)

/// What `encapsulate` makes: a fresh key, and the bytes that let the
/// holder of the private key work out the same one.
public struct EncapsulatedKey {
    /// The key both sides end up with: 32 uniformly random bytes, ready to
    /// use.
    public var sharedKey: SymmetricKey

    /// The bytes to send. They don't need to be kept secret.
    public var ciphertext: Array[UInt8]
}

/// A public key that a fresh symmetric key can be sent to.
public protocol KEMPublicKey {
    /// Creates a key from the bytes a peer sent. Throws `.InvalidEncoding`
    /// or `.InvalidKey` if they aren't a usable key.
    init(wireBytes bytes: &Slice[UInt8]) throws CryptoError

    /// The bytes to send to the peer.
    var wireBytes: Array[UInt8] { get }

    /// Makes a new random key and encrypts it to this public key. Throws
    /// `.InvalidKey` for a degenerate public key, which only a malicious or
    /// broken peer sends.
    func encapsulate() -> EncapsulatedKey throws CryptoError
}

/// A private key for a key encapsulation mechanism: the sender picks a
/// random key and encrypts it to the public key. Unlike a key agreement
/// (`KeyAgreementKey`), only one side needs a key pair, and the result can
/// be used as a key directly.
///
/// This is the shape post-quantum key exchange comes in: `XWingPrivateKey`
/// and `MLKEMPrivateKey` conform. Prefer `XWingPrivateKey` unless a
/// protocol asks for the other.
///
/// It doesn't tell who sent the key, and `HPKE` does the rest of the work
/// when the goal is to encrypt a message.
///
/// # Examples
///
/// ```
/// let mine = XWingPrivateKey.random();
/// send(mine.publicKey.wireBytes);
///
/// // The other side
/// let theirs = try XWingPublicKey(wireBytes: receive());
/// let made = try theirs.encapsulate();
/// send(made.ciphertext);                  // and use made.sharedKey
///
/// // Back here
/// let sharedKey = try mine.decapsulate(receive());
/// ```
public protocol KEMKey: RandomlyGenerated {
    /// The matching public key type, which is also what the peer sends.
    type PublicKey: KEMPublicKey

    /// The public key to send to the peer.
    var publicKey: PublicKey { get }

    /// The key that `encapsulate` returned along with `ciphertext`.
    ///
    /// Throws `.InvalidEncoding` if the ciphertext has the wrong size. If
    /// it was altered or meant for another key, the result is a different
    /// key and no error: the first message decrypted with it fails.
    func decapsulate(ciphertext: &Slice[UInt8]) -> SymmetricKey throws CryptoError
}
