module bignum

/// An arbitrary-precision signed integer.
///
/// `BigInt` grows as needed, so arithmetic never overflows. Division and
/// remainder truncate toward zero, like `Int64` and JavaScript's `BigInt`;
/// `modulo(by:)` gives the non-negative remainder that modular arithmetic
/// wants. Bitwise operators act as if on an infinitely sign-extended two's
/// complement representation.
///
/// # Examples
///
/// ```
/// var n: BigInt = 1;
/// for i in 1..=30 { n *= i; }
/// "\(n)";                                   // "265252859812191058636308480000000"
/// let p: BigInt = "0xffffffffffffffffffffffff";
/// "\(p + 1:#x)";                            // "0x1000000000000000000000000"
/// ```
///
/// # Not for secrets
///
/// How long an operation takes depends on the values: small numbers have
/// fewer limbs, and `modPow` branches on the exponent's bits. Don't compute
/// with private keys, nonces or anything else an attacker shouldn't learn
/// by timing; the `crypto` package has constant-time types for those.
///
/// # Representation
///
/// A sign flag and a magnitude of base-2^32 limbs, least significant first,
/// with no zero limbs at the top. Zero has no limbs and is never negative,
/// so every value has exactly one representation.
@derive(Cloneable)
public struct BigInt {
    var negative: Bool
    var limbs: Array[UInt64]

    /// Builds a value from a sign and magnitude, canonicalizing zero.
    init(negative negative: Bool, limbs limbs: Array[UInt64]) {
        var mag = limbs;
        magNormalize(mag);
        self.negative = negative and mag.count > 0;
        self.limbs = mag;
    }

    /// Zero.
    public init() {
        self.negative = false;
        self.limbs = [];
    }

    /// `|value|` as a `UInt64`, valid for every `Int64` including the minimum.
    static func magnitudeOf(value: Int64) -> UInt64 {
        let bits = UInt64(bitPattern: value);
        if value < 0 { (!bits).addWrapping(1) } else { bits }
    }

    /// 0.
    public static var zero: BigInt { BigInt() }

    /// 1.
    public static var one: BigInt { BigInt(negative: false, limbs: [1]) }

    // MARK: Properties

    /// Whether the value is zero.
    public var isZero: Bool { self.limbs.count == 0 }

    /// Whether the value is below zero.
    public var isNegative: Bool { self.negative }

    /// Whether the value is above zero.
    public var isPositive: Bool { self.negative == false and self.limbs.count > 0 }

    /// Whether the value is even.
    public var isEven: Bool { self.limbs.count == 0 or (self.limbs(0) & 1) == 0 }

    /// -1, 0 or 1.
    public var signum: Int64 {
        if self.negative { -1 } else if self.limbs.count == 0 { 0 } else { 1 }
    }

    /// The number of bits needed for `|self|`; 0 for zero.
    ///
    /// ```
    /// BigInt(from: 255).bitLength;   // 8
    /// ```
    public var bitLength: Int64 { magBitLength(self.limbs) }

    /// Absolute value.
    public func abs() -> BigInt { BigInt(negative: false, limbs: self.limbs) }

    /// `-self`.
    public func negated() -> BigInt { BigInt(negative: self.negative == false, limbs: self.limbs) }

    // MARK: Arithmetic

    /// `self + other`.
    public func adding(other: BigInt) -> BigInt {
        if self.negative == other.negative {
            return BigInt(negative: self.negative, limbs: magAdd(self.limbs, other.limbs));
        }
        // Opposite signs: subtract the smaller magnitude from the larger,
        // which keeps the larger one's sign.
        let order = magCompare(self.limbs, other.limbs);
        if order == 0 { return BigInt(); }
        if order > 0 {
            BigInt(negative: self.negative, limbs: magSub(self.limbs, other.limbs))
        } else {
            BigInt(negative: other.negative, limbs: magSub(other.limbs, self.limbs))
        }
    }

    /// `self - other`.
    public func subtracting(other: BigInt) -> BigInt { self.adding(other.negated()) }

    /// `self * other`.
    public func multiplied(by other: BigInt) -> BigInt {
        BigInt(negative: self.negative != other.negative, limbs: magMul(self.limbs, other.limbs))
    }

    /// The quotient truncated toward zero and the remainder with the
    /// dividend's sign, so `q * divisor + r == self`. Panics on zero.
    ///
    /// ```
    /// BigInt(from: -7).quotientAndRemainder(dividingBy: 2);   // (-3, -1)
    /// ```
    public func quotientAndRemainder(dividingBy divisor: BigInt) -> (BigInt, BigInt) {
        if divisor.isZero { fatalError("BigInt division by zero"); }
        let (q, r) = magDivMod(self.limbs, divisor.limbs);
        (BigInt(negative: self.negative != divisor.negative, limbs: q), BigInt(negative: self.negative, limbs: r))
    }

    /// `self / divisor`, truncated toward zero. Panics on zero.
    public func divided(by divisor: BigInt) -> BigInt {
        let (q, _) = self.quotientAndRemainder(dividingBy: divisor);
        q
    }

    /// `self % divisor`, with the sign of `self`. Panics on zero.
    public func remainder(dividingBy divisor: BigInt) -> BigInt {
        let (_, r) = self.quotientAndRemainder(dividingBy: divisor);
        r
    }

    /// The remainder in `0..<|modulus|`, whatever the signs; the form
    /// modular arithmetic wants. Panics on zero.
    ///
    /// ```
    /// BigInt(from: -7).modulo(by: 3);   // 2
    /// ```
    public func modulo(by modulus: BigInt) -> BigInt {
        let r = self.remainder(dividingBy: modulus);
        if r.negative { r.adding(modulus.abs()) } else { r }
    }

    // MARK: Comparison

    /// Orders by value.
    public func compare(other: BigInt) -> Ordering {
        let c = self.compareValue(other);
        if c < 0 { .Less } else if c > 0 { .Greater } else { .Equal }
    }

    /// -1, 0 or 1 comparing `self` with `other`.
    func compareValue(other: BigInt) -> Int64 {
        if self.negative != other.negative {
            return if self.negative { -1 } else { 1 };
        }
        let c = magCompare(self.limbs, other.limbs);
        if self.negative { 0 - c } else { c }
    }

    /// Whether the two values are equal.
    public func isEqual(to other: BigInt) -> Bool {
        self.negative == other.negative and magCompare(self.limbs, other.limbs) == 0
    }
}
