module crypto.hpke

import crypto.agreement.(KeyAgreementKey, KeyAgreementPublicKey)
import crypto.curve25519.(X25519PrivateKey, X25519PublicKey)
import crypto.digest.(Digest, SHA256)
import crypto.ec.(ECPrivateKey, ECPublicKey, NISTCurve)
import crypto.error.(CryptoError)
import crypto.kem.(EncapsulatedKey, KEMKey, XWingPrivateKey, XWingPublicKey)
import crypto.key.(SymmetricKey)
import crypto.mlkem.(MLKEMParameters, MLKEMPrivateKey, MLKEMPublicKey)
import crypto.random.(RandomlyGenerated)

/// A private key that `HPKE` can decrypt with: `XWingPrivateKey`,
/// `X25519PrivateKey`, `ECPrivateKey` on any of the curves or
/// `MLKEMPrivateKey`. The key type fixes the whole key encapsulation
/// mechanism, its hash included.
///
/// A plain key agreement becomes such a mechanism by making a key pair for
/// every message (DHKEM, RFC 9180 §4.1). The numbers and the use of the
/// others are from draft-ietf-hpke-pq.
public protocol HPKEKey: RandomlyGenerated {
    /// What a message is encrypted to: the matching public key type.
    type Recipient

    /// The mechanism's number in the IANA registry (RFC 9180 §7.1).
    static var kemIdentifier: UInt16 { get }

    /// The size of an encapsulated key, in bytes.
    static var encapsulatedKeySize: Int64 { get }

    /// Makes a random secret and encrypts it to `recipient`. Throws
    /// `.InvalidKey` for a degenerate public key.
    static func encapsulateSecret(to recipient: Recipient) -> EncapsulatedKey throws CryptoError

    /// The secret that `encapsulateSecret` made along with `encapsulated`.
    func decapsulateSecret(encapsulated: &Slice[UInt8]) -> SymmetricKey throws CryptoError
}

extend X25519PrivateKey: HPKEKey {
    public type Recipient = X25519PublicKey
    public static var kemIdentifier: UInt16 { 0x0020 }
    public static var encapsulatedKeySize: Int64 { 32 }

    public static func encapsulateSecret(to recipient: X25519PublicKey) -> EncapsulatedKey throws CryptoError {
        Self.encapsulateSecret(to: recipient, ephemeral: Self.random())
    }

    /// Internal: a known ephemeral key is for reproducing test vectors.
    static func encapsulateSecret(to recipient: X25519PublicKey, ephemeral ephemeral: X25519PrivateKey) -> EncapsulatedKey throws CryptoError {
        DHKEM[X25519PrivateKey, SHA256](identifier: Self.kemIdentifier).encapsulate(to: recipient, ephemeral: ephemeral)
    }

    public func decapsulateSecret(encapsulated: &Slice[UInt8]) -> SymmetricKey throws CryptoError {
        DHKEM[X25519PrivateKey, SHA256](identifier: Self.kemIdentifier).decapsulate(encapsulated, with: self)
    }
}

extend ECPrivateKey[C]: HPKEKey {
    public type Recipient = ECPublicKey[C]
    public static var kemIdentifier: UInt16 { C.kemIdentifier }
    public static var encapsulatedKeySize: Int64 { 1 + 2 * C.coordinateSize }

    public static func encapsulateSecret(to recipient: ECPublicKey[C]) -> EncapsulatedKey throws CryptoError {
        Self.encapsulateSecret(to: recipient, ephemeral: Self.random())
    }

    /// Internal: a known ephemeral key is for reproducing test vectors.
    static func encapsulateSecret(to recipient: ECPublicKey[C], ephemeral ephemeral: ECPrivateKey[C]) -> EncapsulatedKey throws CryptoError {
        DHKEM[ECPrivateKey[C], C.KEMDigest](identifier: Self.kemIdentifier).encapsulate(to: recipient, ephemeral: ephemeral)
    }

    public func decapsulateSecret(encapsulated: &Slice[UInt8]) -> SymmetricKey throws CryptoError {
        DHKEM[ECPrivateKey[C], C.KEMDigest](identifier: Self.kemIdentifier).decapsulate(encapsulated, with: self)
    }
}

extend XWingPrivateKey: HPKEKey {
    public type Recipient = XWingPublicKey
    public static var kemIdentifier: UInt16 { 0x647a }
    public static var encapsulatedKeySize: Int64 { 1120 }

    public static func encapsulateSecret(to recipient: XWingPublicKey) -> EncapsulatedKey throws CryptoError {
        recipient.encapsulate()
    }

    public func decapsulateSecret(encapsulated: &Slice[UInt8]) -> SymmetricKey throws CryptoError {
        self.decapsulate(encapsulated)
    }
}

extend MLKEMPrivateKey[P]: HPKEKey {
    public type Recipient = MLKEMPublicKey[P]
    public static var kemIdentifier: UInt16 { P.kemIdentifier }
    public static var encapsulatedKeySize: Int64 { P.ciphertextSize }

    public static func encapsulateSecret(to recipient: MLKEMPublicKey[P]) -> EncapsulatedKey throws CryptoError {
        recipient.encapsulate()
    }

    public func decapsulateSecret(encapsulated: &Slice[UInt8]) -> SymmetricKey throws CryptoError {
        self.decapsulate(encapsulated)
    }
}

/// The key encapsulation made of a key agreement and a hash (RFC 9180
/// §4.1).
struct DHKEM[K, D] where K: KeyAgreementKey, D: Digest {
    var identifier: UInt16

    /// Encap. `ephemeral` must be a fresh key, used for nothing else.
    func encapsulate(to recipient: K.PublicKey, ephemeral ephemeral: K) -> EncapsulatedKey throws CryptoError {
        let encapsulated = ephemeral.publicKey.wireBytes;
        let agreed = try ephemeral.sharedSecret(with: recipient);
        let secret = try self.secret(agreed.unsafeRawBytes, encapsulated, recipient.wireBytes);
        return .Ok(EncapsulatedKey(sharedKey: secret, ciphertext: encapsulated));
    }

    /// Decap.
    func decapsulate(encapsulated: &Slice[UInt8], with key: K) -> SymmetricKey throws CryptoError {
        let peer = try K.PublicKey(wireBytes: encapsulated);
        let agreed = try key.sharedSecret(with: peer);
        return self.secret(agreed.unsafeRawBytes, encapsulated, key.publicKey.wireBytes);
    }

    /// ExtractAndExpand.
    private func secret(agreed: Array[UInt8], encapsulated: &Slice[UInt8], recipient: Array[UInt8]) -> SymmetricKey throws CryptoError {
        var suite = "KEM".toBytes();
        suite.append(contentsOf: twoBytes(self.identifier));
        let kdf = LabeledHKDF[D](suite: suite);
        var context = encapsulated.toOwned();
        context.append(contentsOf: recipient);
        let prk = kdf.extract(Array[UInt8](), "eae_prk", agreed);
        return kdf.expand(prk, "shared_secret", context, D.digestSize);
    }
}
