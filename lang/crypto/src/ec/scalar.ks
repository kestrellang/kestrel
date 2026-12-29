module crypto.ec

import crypto.modular.(Modulus, limbsFromBytes, bytesFromLimbs, limbsAreZero, limbsAreLess)

/// An integer modulo n, the order of the base point of `C`: the field
/// that private keys, nonces and both halves of an ECDSA signature live
/// in. Held in Montgomery form; every operation is constant-time.
struct CurveScalar[C] where C: NISTCurve {
    var limbs: Array[UInt64]

    /// The value of up to `C.coordinateSize` big-endian bytes, reduced
    /// mod n.
    init(reducing bytes: &Slice[UInt8]) {
        let order = C.order;
        self.limbs = order.encoded(limbsFromBytes(bytes, order.count));
    }

    init(limbs limbs: Array[UInt64]) {
        self.limbs = limbs;
    }

    /// Whether `bytes` is `C.coordinateSize` big-endian bytes holding a
    /// value in [1, n-1], the range of a private key, a nonce and a
    /// signature half. The comparison is constant-time; the answer is
    /// not secret.
    static func isCanonical(bytes: &Slice[UInt8]) -> Bool {
        if bytes.count != C.coordinateSize { return false; }
        let order = C.order;
        let value = limbsFromBytes(bytes, order.count);
        (limbsAreLess(value, order.limbs) & (1 ^ limbsAreZero(value))) == 1
    }

    /// The value as `C.coordinateSize` big-endian bytes.
    func toBytes() -> Array[UInt8] {
        let order = C.order;
        let bytes = bytesFromLimbs(order.decoded(self.limbs));
        bytes((bytes.count - C.coordinateSize)..<bytes.count).toOwned()
    }

    var isZero: Bool { limbsAreZero(self.limbs) == 1 }

    func added(to other: CurveScalar[C]) -> CurveScalar[C] {
        let order = C.order;
        CurveScalar[C](limbs: order.added(self.limbs, other.limbs))
    }

    func multiplied(by other: CurveScalar[C]) -> CurveScalar[C] {
        let order = C.order;
        CurveScalar[C](limbs: order.multiplied(self.limbs, other.limbs))
    }

    /// The inverse mod n by Fermat's little theorem, with a fixed
    /// sequence of operations. Zero maps to zero.
    func inverted() -> CurveScalar[C] {
        let order = C.order;
        CurveScalar[C](limbs: order.inverted(self.limbs))
    }
}
