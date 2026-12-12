module crypto.p256

import crypto.modular.(Modulus, limbsFromBytes, bytesFromLimbs, limbsAreZero, limbsAreLess)

/// An integer modulo n, the order of the P-256 base point: the field
/// that private keys, nonces and both halves of an ECDSA signature live
/// in. Held in Montgomery form; every operation is constant-time.
struct P256Scalar {
    var limbs: Array[UInt64]

    /// n with its Montgomery constants (-n⁻¹ mod 2^64, R mod n and
    /// R² mod n for R = 2^256), precomputed.
    static var order: Modulus {
        let limbs: [UInt64] = [0xf3b9cac2fc632551, 0xbce6faada7179e84, 0xffffffffffffffff, 0xffffffff00000000];
        let one: [UInt64] = [0x0c46353d039cdaaf, 0x4319055258e8617b, 0x0000000000000000, 0x00000000ffffffff];
        let rSquared: [UInt64] = [0x83244c95be79eea2, 0x4699799c49bd6fa6, 0x2845b2392b6bec59, 0x66e12d94f3d95620];
        Modulus(limbs: limbs, negativeInverse: 0xccd1c8aaee00bc4f, one: one, rSquared: rSquared)
    }

    /// The value of up to 32 big-endian bytes, reduced mod n.
    init(reducing bytes: &Slice[UInt8]) {
        self.limbs = P256Scalar.order.encoded(limbsFromBytes(bytes, 4));
    }

    init(limbs limbs: Array[UInt64]) {
        self.limbs = limbs;
    }

    /// Whether 32 big-endian bytes are a value in [1, n-1], the range of
    /// a private key, a nonce and a signature half. The comparison is
    /// constant-time; the answer is not secret.
    static func isCanonical(bytes: &Slice[UInt8]) -> Bool {
        if bytes.count != 32 { return false; }
        let value = limbsFromBytes(bytes, 4);
        (limbsAreLess(value, P256Scalar.order.limbs) & (1 ^ limbsAreZero(value))) == 1
    }

    /// The value as 32 big-endian bytes.
    func toBytes() -> Array[UInt8] {
        bytesFromLimbs(P256Scalar.order.decoded(self.limbs))
    }

    var isZero: Bool { limbsAreZero(self.limbs) == 1 }

    func added(to other: P256Scalar) -> P256Scalar {
        P256Scalar(limbs: P256Scalar.order.added(self.limbs, other.limbs))
    }

    func multiplied(by other: P256Scalar) -> P256Scalar {
        P256Scalar(limbs: P256Scalar.order.multiplied(self.limbs, other.limbs))
    }

    /// The inverse mod n by Fermat's little theorem, with a fixed
    /// sequence of operations. Zero maps to zero.
    func inverted() -> P256Scalar {
        P256Scalar(limbs: P256Scalar.order.inverted(self.limbs))
    }
}
