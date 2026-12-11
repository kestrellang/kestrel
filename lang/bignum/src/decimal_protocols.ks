module bignum

// `Decimal`'s parsing, printing, literals, operators and conversions.

extend Decimal {
    /// @name Parse
    /// Parses `[+|-]digits[.digits][(e|E)[+|-]digits]`, with `_` allowed
    /// between digits. The scale is the number of digits written after the
    /// point, less the exponent: `"1.50"` has scale 2, `"1.5e-3"` scale 4.
    /// `null` for anything else, or an exponent beyond ±1,000,000.
    ///
    /// ```
    /// Decimal(parsing: "-12.340");   // -12.340
    /// Decimal(parsing: "6.02e23");   // 602000000000000000000000
    /// ```
    public init(parsing text: &StringSlice)? {
        let bytes = text.bytes;
        let n = bytes.count;
        var i: Int64 = 0;
        var negative = false;
        if n > 0 and (bytes(0) == 43 or bytes(0) == 45) {
            negative = bytes(0) == 45;
            i = 1;
        }
        // Find the point and the exponent marker.
        let intStart = i;
        while i < n and bytes(i) != 46 and bytes(i) != 101 and bytes(i) != 69 { i = i + 1; }
        let intEnd = i;
        var fracStart = i;
        var fracEnd = i;
        if i < n and bytes(i) == 46 {
            i = i + 1;
            fracStart = i;
            while i < n and bytes(i) != 101 and bytes(i) != 69 { i = i + 1; }
            fracEnd = i;
        }
        var exponent: Int64 = 0;
        if i < n {
            // `bytes(i)` is `e` or `E`: an optionally signed decimal exponent.
            i = i + 1;
            var expNegative = false;
            if i < n and (bytes(i) == 43 or bytes(i) == 45) {
                expNegative = bytes(i) == 45;
                i = i + 1;
            }
            if i == n { return null; }
            while i < n {
                let d = digitValue(bytes(i));
                if d > 9 { return null; }
                exponent = exponent * 10 + d;
                if exponent > 1000000 { return null; }
                i = i + 1;
            }
            if expNegative { exponent = 0 - exponent; }
        }
        if intEnd == intStart and fracEnd == fracStart { return null; }
        // Parse the integer and fraction digits as one run.
        var digits = Array[UInt8](capacity: n);
        var fracDigits: Int64 = 0;
        for j in intStart..<intEnd { digits.append(bytes(j)); }
        for j in fracStart..<fracEnd {
            digits.append(bytes(j));
            if bytes(j) != 95 { fracDigits = fracDigits + 1; }
        }
        guard let .Some(mag) = magParse(digits.asSlice(), 0, digits.count, 10) else { return null; }
        self = Decimal(coefficient: BigInt(negative: negative, limbs: mag), scale: fracDigits - exponent);
    }

    /// The value in plain positional notation, keeping its scale:
    /// `"-12.340"`, `"0.05"`, `"100"`.
    public func toString() -> String {
        self.formatted()
    }

    /// The digits of `|self|` with the point placed, no sign.
    func unsignedDigits() -> String {
        let raw = magToDigits(self.coefficient.limbs, 10, false, false);
        if self.scale == 0 { return raw; }
        let digits = raw.bytes;
        // Zeros in front so at least one digit precedes the point.
        var padded = Array[UInt8](capacity: self.scale + 1);
        for _ in 0..<(self.scale + 1 - digits.count) { padded.append(48); }
        padded.append(contentsOf: digits);
        let pointAt = padded.count - self.scale;
        var out = Array[UInt8](capacity: padded.count + 1);
        for j in 0..<padded.count {
            if j == pointAt { out.append(46); }
            out.append(padded(j));
        }
        String(fromUtf8Unchecked: out.asSlice())
    }
}

extend Decimal: Formattable {
    /// Prints in positional notation. A precision (`\(x:.2)`) rounds half
    /// to even, or pads with zeros, to that many digits after the point;
    /// without one the value's own scale is kept. Width, fill, alignment
    /// and sign work as for integers.
    ///
    /// ```
    /// let price: Decimal = "19.995";
    /// "\(price)";        // "19.995"
    /// "\(price:.2)";     // "20.00"
    /// "\(price:>10.1)";  // "      20.0"
    /// "\(price:+)";      // "+19.995"
    /// ```
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        let value = if let .Some(p) = options.precision {
            self.rounded(scale: p, rounding: .HalfEven)
        } else {
            self
        };
        writer.padIntegral(nonNegative: value.isNegative == false, prefix: "", digits: value.unsignedDigits(), options);
    }
}

// MARK: Literals

extend Decimal: ExpressibleByIntLiteral {
    /// @name Int Literal
    public init(intLiteral value: lang.i64) {
        self = Decimal(coefficient: BigInt(intLiteral: value), scale: 0);
    }
}

extend Decimal: ExpressibleByStringLiteral {
    /// @name String Literal
    /// `let price: Decimal = "19.99";`. Panics if the literal doesn't parse.
    public init(stringLiteral ptr: lang.ptr[lang.i8], length: lang.i64) {
        let text = String(stringLiteral: ptr, length);
        guard let .Some(value) = Decimal(parsing: text) else {
            fatalError("invalid Decimal literal \"\(text)\"");
        }
        self = value;
    }
}

extend Decimal: ExpressibleByFloatLiteral {
    /// @name Float Literal
    /// `let tax: Decimal = 0.0825;`. The literal goes through `Float64`,
    /// then back to the shortest decimal that reads as the same `Float64`,
    /// which recovers what was written for any literal of up to 15
    /// significant digits. Use a string literal for longer ones.
    public init(floatLiteral value: lang.f64) {
        self = Decimal(rounding: Float64(floatLiteral: value));
    }
}

// MARK: Conversions

extend Decimal: Convertible[BigInt] {
    /// @name From BigInt
    public init(from value: BigInt) {
        self = Decimal(coefficient: value, scale: 0);
    }
}

extend Decimal: Convertible[Int64] {
    /// @name From Int64
    public init(from value: Int64) {
        self = Decimal(coefficient: BigInt(from: value), scale: 0);
    }
}

extend Decimal: Convertible[UInt64] {
    /// @name From UInt64
    public init(from value: UInt64) {
        self = Decimal(coefficient: BigInt(from: value), scale: 0);
    }
}

extend Decimal: RoundsFrom[Float64] {
    /// @name Rounding Float64
    /// The shortest decimal that converts back to `value` (what `\(value)`
    /// prints): `Decimal(rounding: 0.1)` is exactly 0.1, not the binary
    /// float's 0.1000000000000000055…. NaN and infinities become 0.
    public init(rounding value: Float64) {
        self = Decimal(parsing: value.formatted()) ?? Decimal();
    }
}

extend Decimal {
    /// @name Exactly Float64
    /// The exact value of the binary float, every digit of it:
    /// `Decimal(exactly: 0.1)` is
    /// 0.1000000000000000055511151231257827021181583404541015625.
    /// `null` for NaN and infinities.
    public init(exactly value: Float64)? {
        let bits = value.bitPattern;
        let biased = Int64(truncating: (bits >> 52) & 0x7FF);
        if biased == 0x7FF { return null; }
        var mantissa = bits & 0xFFFFFFFFFFFFF;
        if biased != 0 { mantissa = mantissa | 0x10000000000000; }
        let negative = (bits >> 63) == 1;
        let e = (if biased == 0 { 1 } else { biased }) - 1075;
        let m = BigInt(negative: negative, limbs: magFromUInt64(mantissa));
        if e >= 0 {
            self = Decimal(coefficient: m.shiftedLeft(by: e), scale: 0);
        } else {
            // m / 2^k == m·5^k / 10^k.
            self = Decimal(coefficient: m.multiplied(by: BigInt(from: 5).pow(0 - e)), scale: 0 - e).normalized();
        }
    }
}

extend Float64: RoundsFrom[Decimal] {
    /// @name Rounding Decimal
    /// The nearest `Float64`.
    public init(rounding value: Decimal) {
        let text = value.toString();
        self = Float64(parsing: text) ?? 0.0;
    }
}

// MARK: Comparison and hashing

extend Decimal: Equatable, Comparable, Matchable, Hashable, Defaultable {
    public func matches(other: Decimal) -> Bool { self.isEqual(to: other) }

    /// Hashes the normalized value, so values equal under `==` (`1.0` and
    /// `1.00`) hash alike.
    public func hash[H](mutating into hasher: H) where H: Hasher {
        let n = self.normalized();
        n.coefficient.hash(into: hasher);
        n.scale.hash(into: hasher);
    }
}

extend Decimal: SignedNumeric {
    /// @name Exactly Int64
    public init(exactly value: Int64)? {
        self = Decimal(from: value);
    }
}

// MARK: Operators

extend Decimal: Addable {
    type Output = Decimal
    public consuming func add(consuming other: Decimal) -> Decimal { self.adding(other) }
}

extend Decimal: Subtractable {
    type Output = Decimal
    public consuming func subtract(consuming other: Decimal) -> Decimal { self.subtracting(other) }
}

extend Decimal: Multipliable {
    type Output = Decimal
    public consuming func multiply(consuming other: Decimal) -> Decimal { self.multiplied(by: other) }
}

extend Decimal: Divisible {
    type Output = Decimal
    public consuming func divide(consuming other: Decimal) -> Decimal { self.divided(by: other) }
}

extend Decimal: Remainder {
    type Output = Decimal
    public consuming func remainder(consuming other: Decimal) -> Decimal { self.remainder(dividingBy: other) }
}

extend Decimal: Negatable {
    type Output = Decimal
    public consuming func negate() -> Decimal { self.negated() }
}

extend Decimal: AddAssign, SubtractAssign, MultiplyAssign, DivideAssign, RemainderAssign {
    public mutating func addAssign(other: Decimal) { self = self.adding(other); }
    public mutating func subtractAssign(other: Decimal) { self = self.subtracting(other); }
    public mutating func multiplyAssign(other: Decimal) { self = self.multiplied(by: other); }
    public mutating func divideAssign(other: Decimal) { self = self.divided(by: other); }
    public mutating func remainderAssign(other: Decimal) { self = self.remainder(dividingBy: other); }
}
