module bignum

// Bitwise operators and shifts on `BigInt`, with the semantics of an
// infinitely sign-extended two's complement representation (the same as
// JavaScript's `BigInt` and Python's `int`).

/// `value` as `count` limbs of two's complement. `count` must leave room
/// for the sign bit.
func toTwosComplement(value: BigInt, count: Int64) -> Array[UInt64] {
    var r = Array[UInt64](capacity: count);
    var carry: UInt64 = 1;
    for i in 0..<count {
        let m: UInt64 = if i < value.limbs.count { value.limbs(i) } else { 0 };
        if value.negative == false {
            r.append(m);
            continue;
        }
        // -m = !m + 1, limb by limb.
        let v = ((!m) & limbMask()) + carry;
        r.append(v & limbMask());
        carry = v >> 32;
    }
    r
}

/// Reads limbs of two's complement (top bit of the last limb is the sign)
/// back into a `BigInt`.
func fromTwosComplement(limbs: Array[UInt64]) -> BigInt {
    if limbs.count == 0 { return BigInt(); }
    let negative = (limbs(limbs.count - 1) >> 31) == 1;
    if negative == false { return BigInt(negative: false, limbs: limbs); }
    var mag = Array[UInt64](capacity: limbs.count);
    var carry: UInt64 = 1;
    for i in 0..<limbs.count {
        let v = ((!limbs(i)) & limbMask()) + carry;
        mag.append(v & limbMask());
        carry = v >> 32;
    }
    BigInt(negative: true, limbs: mag)
}

/// Which bitwise operation `bitwiseOp` applies.
enum BitOp {
    case And
    case Or
    case Xor
}

/// Applies `op` limb by limb to the two's complement forms of `a` and `b`.
func bitwiseOp(a: BigInt, b: BigInt, op: BitOp) -> BigInt {
    let longest = if a.limbs.count > b.limbs.count { a.limbs.count } else { b.limbs.count };
    // One spare limb holds the sign bit.
    let count = longest + 1;
    let x = toTwosComplement(a, count);
    let y = toTwosComplement(b, count);
    var r = Array[UInt64](capacity: count);
    for i in 0..<count {
        let v = match op {
            .And => x(i) & y(i),
            .Or => x(i) | y(i),
            .Xor => x(i) ^ y(i)
        };
        r.append(v);
    }
    fromTwosComplement(r)
}

extend BigInt {
    /// `self << count`; a negative count shifts right.
    public func shiftedLeft(by count: Int64) -> BigInt {
        if count < 0 { return self.shiftedRight(by: 0 - count); }
        BigInt(negative: self.negative, limbs: magShiftLeft(self.limbs, count))
    }

    /// `self >> count`, rounding toward negative infinity like an
    /// arithmetic shift; a negative count shifts left.
    ///
    /// ```
    /// BigInt(from: -5) >> 1;   // -3
    /// ```
    public func shiftedRight(by count: Int64) -> BigInt {
        if count < 0 { return self.shiftedLeft(by: 0 - count); }
        let shifted = magShiftRight(self.limbs, count);
        if self.negative and magHasLowBits(self.limbs, count) {
            // Dropped bits of a negative value round away from zero.
            return BigInt(negative: true, limbs: magAddSmall(shifted, 1));
        }
        BigInt(negative: self.negative, limbs: shifted)
    }

    /// Whether bit `index` of the two's complement form is set.
    ///
    /// ```
    /// BigInt(from: -1).testBit(1000);   // true
    /// ```
    public func testBit(index: Int64) -> Bool {
        let shifted = self.shiftedRight(by: index);
        if shifted.negative {
            // The value's low bit is set when its magnitude is odd.
            return (shifted.limbs(0) & 1) == 1;
        }
        shifted.isZero == false and (shifted.limbs(0) & 1) == 1
    }

    /// `self` wrapped to a signed `bits`-bit integer, like JavaScript's
    /// `BigInt.asIntN`.
    ///
    /// ```
    /// BigInt(from: 255).asIntN(8);   // -1
    /// ```
    public func asIntN(bits: Int64) -> BigInt {
        if bits <= 0 { return BigInt(); }
        let unsigned = self.asUintN(bits);
        if unsigned.testBit(bits - 1) {
            return unsigned.subtracting(BigInt.one.shiftedLeft(by: bits));
        }
        unsigned
    }

    /// `self` wrapped to an unsigned `bits`-bit integer (`self mod 2^bits`),
    /// like JavaScript's `BigInt.asUintN`.
    ///
    /// ```
    /// BigInt(from: -1).asUintN(8);   // 255
    /// ```
    public func asUintN(bits: Int64) -> BigInt {
        if bits <= 0 { return BigInt(); }
        let mask = BigInt.one.shiftedLeft(by: bits).subtracting(BigInt.one);
        bitwiseOp(self, mask, .And)
    }
}

extend BigInt: BitwiseAnd {
    type Output = BigInt
    public consuming func bitwiseAnd(consuming other: BigInt) -> BigInt { bitwiseOp(self, other, .And) }
}

extend BigInt: BitwiseOr {
    type Output = BigInt
    public consuming func bitwiseOr(consuming other: BigInt) -> BigInt { bitwiseOp(self, other, .Or) }
}

extend BigInt: BitwiseXor {
    type Output = BigInt
    public consuming func bitwiseXor(consuming other: BigInt) -> BigInt { bitwiseOp(self, other, .Xor) }
}

extend BigInt: BitwiseNot {
    type Output = BigInt
    /// `~x == -x - 1`.
    public consuming func bitwiseNot() -> BigInt { self.negated().subtracting(BigInt.one) }
}

extend BigInt: LeftShift {
    type Output = BigInt
    public consuming func shiftLeft(consuming by count: Int64) -> BigInt { self.shiftedLeft(by: count) }
}

extend BigInt: RightShift {
    type Output = BigInt
    public consuming func shiftRight(consuming by count: Int64) -> BigInt { self.shiftedRight(by: count) }
}

extend BigInt: BitwiseAndAssign, BitwiseOrAssign, BitwiseXorAssign, LeftShiftAssign[Int64], RightShiftAssign[Int64] {
    public mutating func bitwiseAndAssign(other: BigInt) { self = bitwiseOp(self, other, .And); }
    public mutating func bitwiseOrAssign(other: BigInt) { self = bitwiseOp(self, other, .Or); }
    public mutating func bitwiseXorAssign(other: BigInt) { self = bitwiseOp(self, other, .Xor); }
    public mutating func shiftLeftAssign(by count: Int64) { self = self.shiftedLeft(by: count); }
    public mutating func shiftRightAssign(by count: Int64) { self = self.shiftedRight(by: count); }
}
