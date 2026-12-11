module bignum

/// How to round a value that falls between two representable results.
///
/// # Examples
///
/// ```
/// let x: Decimal = "2.345";
/// x.rounded(scale: 2, rounding: .HalfEven);   // 2.34
/// x.rounded(scale: 2, rounding: .HalfUp);     // 2.35
/// x.rounded(scale: 2, rounding: .Down);       // 2.34
/// ```
public enum RoundingMode: Equatable {
    /// To nearest; ties go to the even neighbour (banker's rounding).
    case HalfEven
    /// To nearest; ties go away from zero (school rounding).
    case HalfUp
    /// To nearest; ties go toward zero.
    case HalfDown
    /// Toward zero (truncation).
    case Down
    /// Away from zero.
    case Up
    /// Toward negative infinity.
    case Floor
    /// Toward positive infinity.
    case Ceiling

    public func isEqual(to other: RoundingMode) -> Bool {
        match (self, other) {
            (.HalfEven, .HalfEven) => true,
            (.HalfUp, .HalfUp) => true,
            (.HalfDown, .HalfDown) => true,
            (.Down, .Down) => true,
            (.Up, .Up) => true,
            (.Floor, .Floor) => true,
            (.Ceiling, .Ceiling) => true,
            _ => false
        }
    }
}

/// `10^exponent` for `exponent >= 0`.
func powerOfTen(exponent: Int64) -> BigInt {
    BigInt(from: 10).pow(exponent)
}

/// `num / den` rounded to an integer by `mode`. `den` must be nonzero.
func divideRounded(num: BigInt, den: BigInt, mode: RoundingMode) -> BigInt {
    let (q, r) = num.quotientAndRemainder(dividingBy: den);
    if r.isZero { return q; }
    // The exact quotient is q + r/den, with r/den in (-1, 1) carrying the
    // sign of the true result.
    let negative = num.isNegative != den.isNegative;
    let half = magCompare(magShiftLeft(r.limbs, 1), den.limbs);
    let awayFromZero = match mode {
        .Down => false,
        .Up => true,
        .Floor => negative,
        .Ceiling => negative == false,
        .HalfUp => half >= 0,
        .HalfDown => half > 0,
        .HalfEven => half > 0 or (half == 0 and q.isEven == false)
    };
    if awayFromZero == false { return q; }
    if negative { q.subtracting(BigInt.one) } else { q.adding(BigInt.one) }
}

/// An arbitrary-precision decimal number: an integer coefficient and a
/// count of digits after the point.
///
/// Addition, subtraction and multiplication are exact. Division can't
/// always be, so `divided(by:scale:rounding:)` takes an explicit scale and
/// rounding mode, and the `/` operator keeps 28 significant digits with
/// half-even rounding. Equality and ordering are by value (`1.0 == 1.00`),
/// but the scale is kept and printed, so `19.90` stays `19.90`.
///
/// # Examples
///
/// ```
/// let price: Decimal = "19.99";
/// let total = price * 3;                  // 59.97
/// let each = total / 7;                   // 8.567142857142857142857142857
/// "\(each:.2)";                           // "8.57"
/// let tax: Decimal = 0.0825;              // float literals convert exactly
/// (price * tax).rounded(scale: 2, rounding: .HalfUp);   // 1.65
/// ```
///
/// # Representation
///
/// `coefficient · 10^-scale` with `scale >= 0`. Values aren't normalized:
/// `1.50` is `(150, 2)` and `1.5` is `(15, 1)`.
@derive(Cloneable)
public struct Decimal {
    var coefficient: BigInt
    var scale: Int64

    /// Builds `coefficient · 10^-scale`; a negative scale is folded into the
    /// coefficient so `scale` is never negative.
    public init(coefficient coefficient: BigInt, scale scale: Int64) {
        if scale >= 0 {
            self.coefficient = coefficient;
            self.scale = scale;
        } else {
            self.coefficient = coefficient.multiplied(by: powerOfTen(0 - scale));
            self.scale = 0;
        }
    }

    /// Zero.
    public init() {
        self.coefficient = BigInt();
        self.scale = 0;
    }

    /// 0.
    public static var zero: Decimal { Decimal() }

    /// 1.
    public static var one: Decimal { Decimal(coefficient: BigInt.one, scale: 0) }

    /// The number of significant digits that `/` keeps.
    public static var divisionPrecision: Int64 { 28 }

    // MARK: Properties

    /// The unscaled integer value: 1999 for 19.99.
    public var significand: BigInt { self.coefficient }

    /// The number of digits after the decimal point: 2 for 19.99.
    public var fractionDigits: Int64 { self.scale }

    /// Whether the value is zero.
    public var isZero: Bool { self.coefficient.isZero }

    /// Whether the value is below zero.
    public var isNegative: Bool { self.coefficient.isNegative }

    /// -1, 0 or 1.
    public var signum: Int64 { self.coefficient.signum }

    /// Absolute value.
    public func abs() -> Decimal { Decimal(coefficient: self.coefficient.abs(), scale: self.scale) }

    /// `-self`.
    public func negated() -> Decimal { Decimal(coefficient: self.coefficient.negated(), scale: self.scale) }

    /// The coefficient rescaled to `scale`, which must be at least
    /// `self.scale`. Exact.
    func scaledCoefficient(atScale target: Int64) -> BigInt {
        if target == self.scale { return self.coefficient; }
        self.coefficient.multiplied(by: powerOfTen(target - self.scale))
    }

    // MARK: Arithmetic

    /// `self + other`, exactly. The result has the larger of the two scales.
    public func adding(other: Decimal) -> Decimal {
        let s = if self.scale > other.scale { self.scale } else { other.scale };
        Decimal(coefficient: self.scaledCoefficient(atScale: s).adding(other.scaledCoefficient(atScale: s)), scale: s)
    }

    /// `self - other`, exactly.
    public func subtracting(other: Decimal) -> Decimal { self.adding(other.negated()) }

    /// `self * other`, exactly. The scales add: `1.5 * 1.25 == 1.875`.
    public func multiplied(by other: Decimal) -> Decimal {
        Decimal(coefficient: self.coefficient.multiplied(by: other.coefficient), scale: self.scale + other.scale)
    }

    /// `self / other` rounded to `scale` digits after the point. Panics on
    /// a zero divisor.
    ///
    /// ```
    /// let a: Decimal = 10;
    /// a.divided(by: 3, scale: 4, rounding: .HalfEven);   // 3.3333
    /// ```
    public func divided(by other: Decimal, scale scale: Int64, rounding rounding: RoundingMode = .HalfEven) -> Decimal {
        if other.isZero { fatalError("Decimal division by zero"); }
        // self/other = (a·10^-sa) / (b·10^-sb); scaling by 10^scale gives
        // a·10^(scale + sb - sa) / b.
        let shift = scale + other.scale - self.scale;
        var num = self.coefficient;
        var den = other.coefficient;
        if shift >= 0 {
            num = num.multiplied(by: powerOfTen(shift));
        } else {
            den = den.multiplied(by: powerOfTen(0 - shift));
        }
        Decimal(coefficient: divideRounded(num, den, rounding), scale: scale)
    }

    /// `self / other` to `Decimal.divisionPrecision` (28) significant
    /// digits, half-even. A quotient that fits drops trailing zeros down to
    /// the scale difference (`10.00 / 2 == 5.00`, `1 / 4 == 0.25`); one
    /// that doesn't keeps all 28 digits. This matches IEEE 754 decimal and
    /// Python's `decimal` at 28 digits. Panics on a zero divisor.
    public func divided(by other: Decimal) -> Decimal {
        if other.isZero { fatalError("Decimal division by zero"); }
        // Integer digits of the quotient, exact or one too many; asking
        // for one extra digit guarantees at least `divisionPrecision`
        // significant digits, and the excess is trimmed below.
        let intDigits = (self.coefficient.decimalDigitCount - self.scale) - (other.coefficient.decimalDigitCount - other.scale) + 1;
        let preferred = if self.scale > other.scale { self.scale - other.scale } else { 0 };
        // Never below `preferred`, so an exact quotient can reach it.
        var scale = Decimal.divisionPrecision + 1 - intDigits;
        if scale < preferred { scale = preferred; }
        // An exact quotient fits in this scale iff the remainder is zero.
        let shifted = self.divided(by: other, scale: scale, rounding: .Down);
        if shifted.multiplied(by: other).isEqual(to: self) {
            let trimmed = shifted.trimmed(downTo: preferred);
            if trimmed.coefficient.decimalDigitCount <= Decimal.divisionPrecision { return trimmed; }
        }
        // Inexact, or exact but too long: round to exactly
        // `divisionPrecision` significant digits, even below `preferred`.
        let excess = shifted.coefficient.decimalDigitCount - Decimal.divisionPrecision;
        self.divided(by: other, scale: scale - excess, rounding: .HalfEven)
    }

    /// The remainder of truncating division, with the sign of `self`:
    /// `self - other * trunc(self / other)`. Exact. Panics on zero.
    ///
    /// ```
    /// let a: Decimal = "7.5";
    /// a.remainder(dividingBy: 2);   // 1.5
    /// ```
    public func remainder(dividingBy other: Decimal) -> Decimal {
        if other.isZero { fatalError("Decimal division by zero"); }
        let s = if self.scale > other.scale { self.scale } else { other.scale };
        let r = self.scaledCoefficient(atScale: s).remainder(dividingBy: other.scaledCoefficient(atScale: s));
        Decimal(coefficient: r, scale: s)
    }

    // MARK: Rounding and scale

    /// The value rounded (or zero-padded) to `scale` digits after the point.
    ///
    /// ```
    /// let x: Decimal = "2.5";
    /// x.rounded(scale: 0, rounding: .HalfEven);   // 2
    /// x.rounded(scale: 3, rounding: .HalfEven);   // 2.500
    /// ```
    public func rounded(scale scale: Int64, rounding rounding: RoundingMode = .HalfEven) -> Decimal {
        if scale >= self.scale {
            return Decimal(coefficient: self.scaledCoefficient(atScale: scale), scale: scale);
        }
        let divisor = powerOfTen(self.scale - scale);
        Decimal(coefficient: divideRounded(self.coefficient, divisor, rounding), scale: scale)
    }

    /// The value with trailing fractional zeros removed: `1.500` is `1.5`.
    public func normalized() -> Decimal { self.trimmed(downTo: 0) }

    /// Drops trailing zero digits while the scale stays at least `minimum`.
    func trimmed(downTo minimum: Int64) -> Decimal {
        var c = self.coefficient;
        var s = self.scale;
        if c.isZero { return Decimal(coefficient: c, scale: minimum); }
        let ten = BigInt(from: 10);
        while s > minimum {
            let (q, r) = c.quotientAndRemainder(dividingBy: ten);
            if r.isZero == false { break; }
            c = q;
            s = s - 1;
        }
        Decimal(coefficient: c, scale: s)
    }

    /// The integer part, rounded by `rounding` (toward zero by default).
    ///
    /// ```
    /// let x: Decimal = "-2.7";
    /// x.toBigInt();                     // -2
    /// x.toBigInt(rounding: .Floor);     // -3
    /// ```
    public func toBigInt(rounding rounding: RoundingMode = .Down) -> BigInt {
        self.rounded(scale: 0, rounding: rounding).coefficient
    }

    // MARK: Comparison

    /// -1, 0 or 1 comparing values.
    func compareValue(other: Decimal) -> Int64 {
        let s = if self.scale > other.scale { self.scale } else { other.scale };
        self.scaledCoefficient(atScale: s).compareValue(other.scaledCoefficient(atScale: s))
    }

    /// Orders by value.
    public func compare(other: Decimal) -> Ordering {
        let c = self.compareValue(other);
        if c < 0 { .Less } else if c > 0 { .Greater } else { .Equal }
    }

    /// Whether the values are equal, ignoring scale: `1.0 == 1.00`.
    public func isEqual(to other: Decimal) -> Bool { self.compareValue(other) == 0 }
}

extend BigInt {
    /// The number of decimal digits in `|self|`; 1 for zero.
    var decimalDigitCount: Int64 {
        let bits = self.bitLength;
        if bits == 0 { return 1; }
        // d - 1 = ⌊(bits-1)·log10 2⌋ (the constant slightly underestimates
        // log10 2), so 10^(d-1) <= 2^(bits-1) <= |self| < 10^(d+1): the true
        // count is d or d + 1.
        let d = (bits - 1) * 3010299 / 10000000 + 1;
        if magCompare(self.limbs, powerOfTen(d).limbs) >= 0 { d + 1 } else { d }
    }
}
