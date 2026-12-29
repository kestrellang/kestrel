module crypto.ec

import crypto.digest.(Digest)
import crypto.modular.(Modulus)

/// A NIST prime curve: `P256`, `P384` or `P521`.
///
/// Pick a curve by naming it as a type argument, as in
/// `ECPrivateKey[P384].random()`. A key's curve is part of its type, so
/// keys on different curves can't be mixed up. The set of curves is
/// closed: the arithmetic behind the protocol is internal.
public protocol NISTCurve: Copyable {
    /// The field the coordinates live in.
    type Field: PrimeFieldElement

    /// The size of a coordinate and of a private scalar, in bytes: 32,
    /// 48 or 66.
    static var coordinateSize: Int64 { get }

    /// The size of the group order n in bits.
    static var orderBitCount: Int64 { get }

    /// The constant b of y² = x³ - 3x + b, and the base point G.
    static var curveB: Field { get }
    static var generatorX: Field { get }
    static var generatorY: Field { get }

    /// The group order n, ready for arithmetic.
    static var order: Modulus { get }

    /// The curve's OID, DER-encoded without tag and length.
    static var objectIdentifier: Array[UInt8] { get }

    /// The hash and the number of the curve's key encapsulation mechanism
    /// in HPKE (RFC 9180 §7.1).
    type KEMDigest: Digest
    static var kemIdentifier: UInt16 { get }
}

/// An element of a prime field GF(p). Every operation is constant-time
/// unless it says otherwise.
protocol PrimeFieldElement: Copyable {
    /// The size of an encoded element, in bytes.
    static var byteCount: Int64 { get }

    static var zero: Self { get }
    static var one: Self { get }

    /// Loads `byteCount` big-endian bytes, reducing them mod p. Use
    /// `decoding` where a value of p or more must be rejected.
    init(bytes bytes: &Slice[UInt8])

    /// The value as `byteCount` big-endian bytes.
    func toBytes() -> Array[UInt8]

    func added(to o: Self) -> Self
    func subtracting(o: Self) -> Self
    func multiplied(by o: Self) -> Self

    /// The inverse, `self^(p - 2)`; zero maps to zero.
    func inverted() -> Self

    /// 1 if the value is zero, else 0.
    var isZero: UInt64 { get }

    /// 1 if the values are equal, else 0.
    func isEqual(to o: Self) -> UInt64

    /// `other` when `choice` is 1, `self` when it is 0, without branching.
    func selected(other: Self, when choice: UInt64) -> Self
}

extend PrimeFieldElement {
    func squared() -> Self { self.multiplied(by: self) }

    /// `self^exponent` for a **public** exponent, most significant limb
    /// first: it branches on the exponent's bits.
    func power(exponent: Array[UInt64]) -> Self {
        var result = Self.one;
        for limb in exponent {
            var bit: Int64 = 63;
            while bit >= 0 {
                result = result.squared();
                if (limb >> bit) & 1 == 1 { result = result.multiplied(by: self); }
                bit -= 1;
            }
        }
        result
    }

    /// Loads a big-endian coordinate, or null if it has the wrong length
    /// or is not below p. For public values only: it may branch.
    static func decoding(bytes: &Slice[UInt8]) -> Self? {
        if bytes.count != Self.byteCount { return null; }
        let element = Self(bytes: bytes);
        // A canonical value survives the round trip unchanged.
        let canonical = element.toBytes();
        for i in 0..<Self.byteCount {
            if canonical(i) != bytes(i) { return null; }
        }
        element
    }
}
