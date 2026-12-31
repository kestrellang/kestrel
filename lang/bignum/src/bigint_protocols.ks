module bignum

// `BigInt`'s conformances: literals, comparison, hashing, operators and
// conversions to and from the fixed-width numeric types.

// MARK: Literals

extend BigInt: ExpressibleByIntLiteral {
    /// @name Int Literal
    /// `let n: BigInt = 42;`. Integer literals stop at `Int64`'s range;
    /// write larger constants as string literals.
    public init(intLiteral value: lang.i64) {
        let v = Int64(intLiteral: value);
        self = BigInt(negative: v < 0, limbs: magFromUInt64(BigInt.magnitudeOf(v)));
    }
}

extend BigInt: ExpressibleByStringLiteral {
    /// @name String Literal
    /// `let n: BigInt = "123456789012345678901234567890";`. Accepts what
    /// `init(parsing:)` does and panics on anything else, since a literal
    /// that doesn't parse is a bug in the program.
    public init(stringLiteral ptr: lang.ptr[lang.i8], length: lang.i64) {
        let text = String(stringLiteral: ptr, length);
        guard let .Some(value) = BigInt(parsing: text) else {
            fatalError("invalid BigInt literal \"\(text)\"");
        }
        self = value;
    }
}

// MARK: Comparison and hashing

extend BigInt: Equatable, Comparable, Matchable, Hashable, Defaultable {
    public func matches(other: BigInt) -> Bool { self.isEqual(to: other) }

    public func hash[H](mutating into hasher: H) where H: Hasher {
        self.negative.hash(into: hasher);
        self.limbs.hash(into: hasher);
    }
}

extend BigInt: SignedNumeric {
    /// @name Exactly Int64
    /// Always succeeds: every `Int64` fits.
    public init(exactly value: Int64)? {
        self = BigInt(from: value);
    }
}

extend BigInt: Steppable {
    public func successor() -> BigInt { self.adding(BigInt.one) }
    public func predecessor() -> BigInt { self.subtracting(BigInt.one) }

    /// `other - self`, truncated to `Int64` as `Steppable` allows.
    public func distance(to other: BigInt) -> Int64 { Int64(truncating: other.subtracting(self)) }
}

// MARK: Arithmetic operators

extend BigInt: Addable {
    type Output = BigInt
    public consuming func add(consuming other: BigInt) -> BigInt { self.adding(other) }
}

extend BigInt: Subtractable {
    type Output = BigInt
    public consuming func subtract(consuming other: BigInt) -> BigInt { self.subtracting(other) }
}

extend BigInt: Multipliable {
    type Output = BigInt
    public consuming func multiply(consuming other: BigInt) -> BigInt { self.multiplied(by: other) }
}

extend BigInt: Divisible {
    type Output = BigInt
    public consuming func divide(consuming other: BigInt) -> BigInt { self.divided(by: other) }
}

extend BigInt: Remainder {
    type Output = BigInt
    public consuming func remainder(consuming other: BigInt) -> BigInt { self.remainder(dividingBy: other) }
}

extend BigInt: Negatable {
    type Output = BigInt
    public consuming func negate() -> BigInt { self.negated() }
}

extend BigInt: AddAssign, SubtractAssign, MultiplyAssign, DivideAssign, RemainderAssign {
    public mutating func addAssign(other: BigInt) { self = self.adding(other); }
    public mutating func subtractAssign(other: BigInt) { self = self.subtracting(other); }
    public mutating func multiplyAssign(other: BigInt) { self = self.multiplied(by: other); }
    public mutating func divideAssign(other: BigInt) { self = self.divided(by: other); }
    public mutating func remainderAssign(other: BigInt) { self = self.remainder(dividingBy: other); }
}

// MARK: Conversions from fixed-width integers

extend BigInt: Convertible[Int64] {
    /// @name From Int64
    public init(from value: Int64) {
        self = BigInt(negative: value < 0, limbs: magFromUInt64(BigInt.magnitudeOf(value)));
    }
}

extend BigInt: Convertible[Int32] {
    /// @name From Int32
    public init(from value: Int32) { self = BigInt(from: Int64(from: value)); }
}

extend BigInt: Convertible[Int16] {
    /// @name From Int16
    public init(from value: Int16) { self = BigInt(from: Int64(from: value)); }
}

extend BigInt: Convertible[Int8] {
    /// @name From Int8
    public init(from value: Int8) { self = BigInt(from: Int64(from: value)); }
}

extend BigInt: Convertible[UInt64] {
    /// @name From UInt64
    public init(from value: UInt64) {
        self = BigInt(negative: false, limbs: magFromUInt64(value));
    }
}

extend BigInt: Convertible[UInt32] {
    /// @name From UInt32
    public init(from value: UInt32) { self = BigInt(from: UInt64(from: value)); }
}

extend BigInt: Convertible[UInt16] {
    /// @name From UInt16
    public init(from value: UInt16) { self = BigInt(from: UInt64(from: value)); }
}

extend BigInt: Convertible[UInt8] {
    /// @name From UInt8
    public init(from value: UInt8) { self = BigInt(from: UInt64(from: value)); }
}

// MARK: Conversions to fixed-width integers

extend BigInt {
    /// The low 64 bits of the two's complement representation.
    func truncatedBits() -> UInt64 {
        let low = magLow64(self.limbs);
        if self.negative { (!low).addWrapping(1) } else { low }
    }
}

extend Int64: NarrowsFrom[BigInt] {
    /// @name Exactly BigInt
    public init(exactly value: BigInt)? {
        if value.bitLength > 64 { return null; }
        let mag = magLow64(value.limbs);
        let limit: UInt64 = 0x8000000000000000;
        if value.negative {
            if mag > limit { return null; }
        } else if mag >= limit {
            return null;
        }
        self = Int64(bitPattern: value.truncatedBits());
    }

    /// @name Truncating BigInt
    public init(truncating value: BigInt) {
        self = Int64(bitPattern: value.truncatedBits());
    }

    /// @name Clamping BigInt
    public init(clamping value: BigInt) {
        if let .Some(v) = Int64(exactly: value) {
            self = v;
        } else if value.negative {
            self = Int64.minValue;
        } else {
            self = Int64.maxValue;
        }
    }
}

extend UInt64: NarrowsFrom[BigInt] {
    /// @name Exactly BigInt
    public init(exactly value: BigInt)? {
        if value.negative or value.bitLength > 64 { return null; }
        self = magLow64(value.limbs);
    }

    /// @name Truncating BigInt
    public init(truncating value: BigInt) {
        self = value.truncatedBits();
    }

    /// @name Clamping BigInt
    public init(clamping value: BigInt) {
        if value.negative {
            self = 0;
        } else if value.bitLength > 64 {
            self = UInt64.maxValue;
        } else {
            self = magLow64(value.limbs);
        }
    }
}

// MARK: Floating point

extend Float64: RoundsFrom[BigInt] {
    /// @name Rounding BigInt
    /// The nearest `Float64`, ties to even; infinity past `Float64.maxValue`.
    ///
    /// ```
    /// Float64(rounding: BigInt(parsing: "9007199254740993")!);   // 9007199254740992.0
    /// ```
    public init(rounding value: BigInt) {
        self = bigIntToFloat64(value);
    }
}

/// Rounds `value` to the nearest `Float64` by assembling the IEEE bits
/// directly, so the result is correctly rounded at every size.
func bigIntToFloat64(value: BigInt) -> Float64 {
    let signBit: UInt64 = if value.negative { 0x8000000000000000 } else { 0 };
    let bits = value.bitLength;
    if bits == 0 { return Float64(bitPattern: 0); }
    // Exact below 2^53: the hardware conversion is already precise.
    if bits <= 53 {
        let f = Float64(rounding: Int64(truncating: magLow64(value.limbs)));
        return Float64(bitPattern: f.bitPattern | signBit);
    }
    // Keep the top 54 bits (53 + one rounding bit), plus a sticky flag
    // for anything below them, then round half to even.
    let dropped = bits - 54;
    let top = magLow64(magShiftRight(value.limbs, dropped));
    let sticky = magHasLowBits(value.limbs, dropped);
    var mantissa = top >> 1;
    let roundBit = top & 1;
    if roundBit == 1 and (sticky or (mantissa & 1) == 1) {
        mantissa = mantissa + 1;
    }
    var exponent = bits - 1;
    // Rounding up can carry into a 54th bit.
    if mantissa == 0x20000000000000 {
        mantissa = mantissa >> 1;
        exponent = exponent + 1;
    }
    if exponent > 1023 { return Float64(bitPattern: signBit | 0x7FF0000000000000); }
    let biased = UInt64(truncating: exponent + 1023);
    Float64(bitPattern: signBit | (biased << 52) | (mantissa & 0xFFFFFFFFFFFFF))
}

extend BigInt: NarrowsFrom[Float64] {
    /// @name Exactly Float64
    /// The value when `value` is a whole number; `null` for a fraction,
    /// NaN or infinity.
    public init(exactly value: Float64)? {
        guard let .Some(v) = BigInt.fromFloat64(value, exact: true) else { return null; }
        self = v;
    }

    /// @name Truncating Float64
    /// Drops the fraction toward zero; NaN and infinities become 0.
    public init(truncating value: Float64) {
        self = BigInt.fromFloat64(value, exact: false) ?? BigInt();
    }

    /// @name Clamping Float64
    /// Same as `truncating:`, as every finite float fits.
    public init(clamping value: Float64) {
        self = BigInt.fromFloat64(value, exact: false) ?? BigInt();
    }
}

extend BigInt {
    /// Decodes a finite float's bits into a `BigInt`, truncating any
    /// fraction, or `null` for NaN, infinity, or (when `exact`) a fraction.
    static func fromFloat64(value: Float64, exact exact: Bool) -> BigInt? {
        let bits = value.bitPattern;
        let biased = Int64(truncating: (bits >> 52) & 0x7FF);
        if biased == 0x7FF { return null; }
        let negative = (bits >> 63) == 1;
        var mantissa = bits & 0xFFFFFFFFFFFFF;
        if biased != 0 { mantissa = mantissa | 0x10000000000000; }
        // value = mantissa · 2^(biased - 1075)
        let shift = biased - 1075;
        let mag = magFromUInt64(mantissa);
        if shift >= 0 {
            return .Some(BigInt(negative: negative, limbs: magShiftLeft(mag, shift)));
        }
        if exact and magHasLowBits(mag, 0 - shift) { return null; }
        .Some(BigInt(negative: negative, limbs: magShiftRight(mag, 0 - shift)))
    }
}
