module crypto.signature

import crypto.bytes.(ByteValue)

/// A digital signature: the bytes a `SigningKey` produces and a
/// `VerifyingKey` checks.
///
/// One type serves every algorithm, so code that picks the algorithm at
/// run time (a JWT `alg` header) can carry a signature without knowing
/// which kind it is. The bytes are the algorithm's fixed-size form: 64
/// bytes for Ed25519 (`R ‖ S`), two coordinates for ECDSA (`r ‖ s`), the
/// modulus length for RSA. A signature of the wrong length or kind simply fails
/// to verify.
///
/// `hexString`, `base64String`, `init(hex:)?`, `init(base64:)?` and `==`
/// come from `ByteValue`.
public struct Signature: ByteValue, Equatable, Hashable {
    private var storage: Array[UInt8];

    public init(bytes bytes: &Slice[UInt8]) {
        self.storage = bytes.toOwned();
    }

    /// The raw signature bytes.
    public var bytes: Array[UInt8] { self.storage }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        hasher.write(self.storage.asSlice());
    }
}

/// A public key that checks signatures.
///
/// The protocol has no associated types or generic requirements, so
/// `any VerifyingKey` works: a key set can hold Ed25519, RSA and ECDSA
/// keys side by side. Each conforming key is bound to one algorithm,
/// hash and padding included, so a key can't be talked into verifying
/// under a weaker scheme than the one it was loaded for.
///
/// # Examples
///
/// ```
/// if publicKey.isValidSignature(signature, for: message) { accept(); }
/// ```
public protocol VerifyingKey {
    /// Whether `signature` is this key's signature over `message`.
    /// A malformed signature is just invalid: this never throws.
    func isValidSignature(signature: Signature, for message: &Slice[UInt8]) -> Bool
}

/// A private key that produces signatures.
///
/// Key generation is not part of the protocol, because algorithms need
/// different inputs for it; each key type has its own.
///
/// # Examples
///
/// ```
/// let key = Ed25519PrivateKey.random();
/// let signature = key.signature(for: message);
/// let ok = key.publicKey.isValidSignature(signature, for: message);
/// ```
public protocol SigningKey {
    /// The matching public key type.
    type PublicKey: VerifyingKey

    /// The public key that verifies this key's signatures.
    var publicKey: PublicKey { get }

    /// Signs `message`.
    func signature(for message: &Slice[UInt8]) -> Signature
}
