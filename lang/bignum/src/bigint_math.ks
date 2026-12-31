module bignum

// Number-theoretic helpers on `BigInt`: powers, modular arithmetic, gcd,
// integer square root and byte conversion. These are what RSA, ECC and
// JavaScript's `**` need.

extend BigInt {
    /// `self` raised to `exponent` by repeated squaring. Panics on a
    /// negative exponent.
    ///
    /// ```
    /// BigInt(from: 2).pow(100);   // 1267650600228229401496703205376
    /// ```
    public func pow(exponent: Int64) -> BigInt {
        if exponent < 0 { fatalError("BigInt.pow with a negative exponent"); }
        var result = BigInt.one;
        var base = self;
        var e = exponent;
        while e > 0 {
            if (e & 1) == 1 { result = result.multiplied(by: base); }
            e = e >> 1;
            if e > 0 { base = base.multiplied(by: base); }
        }
        result
    }

    /// `self^exponent mod modulus`, in `0..<|modulus|`, by left-to-right
    /// square-and-multiply. Panics on a zero modulus or negative exponent.
    ///
    /// Not constant-time: don't use it with a secret exponent where timing
    /// is observable.
    ///
    /// ```
    /// BigInt(from: 4).modPow(BigInt(from: 13), modulus: BigInt(from: 497));   // 445
    /// ```
    public func modPow(exponent: BigInt, modulus modulus: BigInt) -> BigInt {
        if modulus.isZero { fatalError("BigInt.modPow with a zero modulus"); }
        if exponent.negative { fatalError("BigInt.modPow with a negative exponent"); }
        let m = modulus.abs();
        if m.isEqual(to: BigInt.one) { return BigInt(); }
        let base = self.modulo(by: m);
        var result = BigInt.one;
        var i = exponent.bitLength - 1;
        while i >= 0 {
            result = result.multiplied(by: result).modulo(by: m);
            let limb = exponent.limbs(i / 32);
            if ((limb >> (i % 32)) & 1) == 1 {
                result = result.multiplied(by: base).modulo(by: m);
            }
            i = i - 1;
        }
        result
    }

    /// The greatest common divisor of `|self|` and `|other|`; `gcd(0, 0)`
    /// is 0.
    public func gcd(other: BigInt) -> BigInt {
        var a = self.abs();
        var b = other.abs();
        while b.isZero == false {
            let r = a.remainder(dividingBy: b);
            a = b;
            b = r;
        }
        a
    }

    /// The least common multiple of `|self|` and `|other|`; 0 if either is.
    public func lcm(other: BigInt) -> BigInt {
        if self.isZero or other.isZero { return BigInt(); }
        self.abs().divided(by: self.gcd(other)).multiplied(by: other.abs())
    }

    /// The `x` in `0..<|modulus|` with `self · x ≡ 1 (mod modulus)`, or
    /// `null` when `self` and `modulus` share a factor.
    ///
    /// ```
    /// BigInt(from: 3).modInverse(modulus: BigInt(from: 11));   // 4
    /// ```
    public func modInverse(modulus modulus: BigInt) -> BigInt? {
        if modulus.isZero { return null; }
        let m = modulus.abs();
        // Extended Euclid, tracking only the coefficient of `self`.
        var r0 = self.modulo(by: m);
        var r1 = m;
        var s0 = BigInt.one;
        var s1 = BigInt();
        while r1.isZero == false {
            let (q, r) = r0.quotientAndRemainder(dividingBy: r1);
            r0 = r1;
            r1 = r;
            let s = s0.subtracting(q.multiplied(by: s1));
            s0 = s1;
            s1 = s;
        }
        if r0.isEqual(to: BigInt.one) == false { return null; }
        .Some(s0.modulo(by: m))
    }

    /// `⌊√self⌋` by Newton's method. Panics on a negative value.
    ///
    /// ```
    /// BigInt(parsing: "1000000000000000000000")!.isqrt();   // 31622776601
    /// ```
    public func isqrt() -> BigInt {
        if self.negative { fatalError("BigInt.isqrt of a negative value"); }
        if self.isZero { return BigInt(); }
        // Start above the root so the iteration decreases monotonically.
        var x = BigInt.one.shiftedLeft(by: (self.bitLength + 1) / 2);
        loop {
            let y = x.adding(self.divided(by: x)).shiftedRight(by: 1);
            if y.compareValue(x) >= 0 { return x; }
            x = y;
        }
    }

    /// The magnitude as big-endian bytes with no leading zeros (empty for
    /// zero). The sign is dropped.
    ///
    /// ```
    /// BigInt(from: 0x1234).toBytesBigEndian();   // [0x12, 0x34]
    /// ```
    public func toBytesBigEndian() -> Array[UInt8] {
        var out = Array[UInt8](capacity: self.limbs.count * 4);
        var i = self.limbs.count - 1;
        while i >= 0 {
            let limb = self.limbs(i);
            var shift: Int64 = 24;
            while shift >= 0 {
                let byte = UInt8(truncating: (limb >> shift) & 0xFF);
                // Skip leading zero bytes of the top limb.
                if out.count > 0 or byte != 0 { out.append(byte); }
                shift = shift - 8;
            }
            i = i - 1;
        }
        out
    }

    /// @name From Bytes Big-Endian
    /// The non-negative value of big-endian `bytes`.
    ///
    /// ```
    /// BigInt(fromBytesBigEndian: [0x01, 0x00]);   // 256
    /// ```
    public init(fromBytesBigEndian bytes: &Slice[UInt8]) {
        var mag = Array[UInt64](capacity: bytes.count / 4 + 1);
        var limb: UInt64 = 0;
        var shift: Int64 = 0;
        var i = bytes.count - 1;
        while i >= 0 {
            limb = limb | (UInt64(from: bytes(i)) << shift);
            shift = shift + 8;
            if shift == 32 {
                mag.append(limb);
                limb = 0;
                shift = 0;
            }
            i = i - 1;
        }
        if shift > 0 { mag.append(limb); }
        self = BigInt(negative: false, limbs: mag);
    }
}
