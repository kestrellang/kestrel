module crypto.digest

/// A hash that is safe under a digital signature.
///
/// A signature covers the digest, not the message, so whoever can find
/// two messages with one digest can move a signature between them. This
/// protocol marks the hashes for which nobody can: SHA-2, SHA-3,
/// BLAKE2b and BLAKE3. MD5 and SHA-1 have practical collisions and don't conform, so
/// `ECDSASigningKey[P256, SHA1]` does not type-check. HMAC, HKDF and
/// PBKDF2 take any `Digest`, because collisions don't break them.
public protocol SignatureDigest: Digest {}

extend SHA224: SignatureDigest {}
extend SHA256: SignatureDigest {}
extend SHA384: SignatureDigest {}
extend SHA512: SignatureDigest {}
extend SHA512_256: SignatureDigest {}
extend SHA3_224: SignatureDigest {}
extend SHA3_256: SignatureDigest {}
extend SHA3_384: SignatureDigest {}
extend SHA3_512: SignatureDigest {}
extend BLAKE2b256: SignatureDigest {}
extend BLAKE2b512: SignatureDigest {}
extend BLAKE3: SignatureDigest {}

/// A hash function that RSA PKCS #1 v1.5 signatures can name.
///
/// That scheme signs a DER `DigestInfo` holding the hash's algorithm
/// identifier in front of the digest (RFC 8017 §9.2), so it only works
/// with hashes that have a registered identifier. Only the SHA-2 family
/// conforms here: `RSAPKCS1VerifyingKey[MD5]` does not type-check.
public protocol PKCS1Digest: SignatureDigest {
    /// The DER `DigestInfo` up to, but not including, the digest bytes.
    static var digestInfoPrefix: Array[UInt8] { get }
}

extend SHA224: PKCS1Digest {
    public static var digestInfoPrefix: Array[UInt8] {
        [0x30, 0x2d, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x04, 0x05, 0x00, 0x04, 0x1c]
    }
}

extend SHA256: PKCS1Digest {
    public static var digestInfoPrefix: Array[UInt8] {
        [0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20]
    }
}

extend SHA384: PKCS1Digest {
    public static var digestInfoPrefix: Array[UInt8] {
        [0x30, 0x41, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02, 0x05, 0x00, 0x04, 0x30]
    }
}

extend SHA512: PKCS1Digest {
    public static var digestInfoPrefix: Array[UInt8] {
        [0x30, 0x51, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03, 0x05, 0x00, 0x04, 0x40]
    }
}
