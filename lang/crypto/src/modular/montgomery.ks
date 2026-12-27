module crypto.modular

import crypto.bytes.(bitMask)

// Constant-time modular arithmetic on fixed-width integers.
//
// A general big integer such as `bignum.BigInt` is variable-time: its limb
// count follows the value and its algorithms branch on the bits. That is
// useless for private keys. Everything here instead works on a limb count
// fixed by the modulus, runs the same instructions whatever the values
// are, and selects results by mask.
//
// A number is an `Array[UInt64]` of 64-bit limbs, least significant
// first, always exactly `Modulus.count` long. Multiplication is in
// Montgomery form: x is held as x·R mod n with R = 2^(64·count), which
// turns the reduction after each product into shifts and multiplies with
// no division (Montgomery 1985; the loop is the CIOS variant of Koç,
// Acar and Kaliski 1996).
//
// The primitives use the wrapping operators so that nothing traps in an
// unoptimized build, and take carries out by bit arithmetic instead of by
// comparison, so there is no flag for the compiler to branch on.

/// `a + b + carry` as (sum, carry out). `carry` is 0 or 1.
func addCarry(a: UInt64, b: UInt64, carry: UInt64) -> (UInt64, UInt64) {
    let sum = a.addWrapping(b).addWrapping(carry);
    // A carry leaves bit 63 when both operands had it set, or when one
    // did and the sum doesn't.
    (sum, ((a & b) | ((a | b) & !sum)) >> 63)
}

/// `a - b - borrow` as (difference, borrow out). `borrow` is 0 or 1.
func subtractBorrow(a: UInt64, b: UInt64, borrow: UInt64) -> (UInt64, UInt64) {
    let difference = a.subtractWrapping(b).subtractWrapping(borrow);
    (difference, ((!a & b) | ((!a | b) & difference)) >> 63)
}

/// `accumulator + a·b + carry` as (low, high). The largest possible
/// value is (2^64-1)² + 2(2^64-1) = 2^128 - 1, so it always fits.
func multiplyAdd(accumulator: UInt64, a: UInt64, b: UInt64, carry: UInt64) -> (UInt64, UInt64) {
    let (low, high) = a.multiplyFull(b);
    let (sum1, carry1) = addCarry(low, accumulator, 0);
    let (sum2, carry2) = addCarry(sum1, carry, 0);
    (sum2, high.addWrapping(carry1).addWrapping(carry2))
}

/// Big-endian bytes as `count` little-endian limbs. Bytes beyond the
/// width are dropped; the caller sizes the input.
func limbsFromBytes(bytes: &Slice[UInt8], count: Int64) -> Array[UInt64] {
    var limbs = Array[UInt64](repeating: 0, count: count);
    for i in 0..<bytes.count {
        let position = bytes.count - 1 - i;
        if position / 8 < count {
            limbs(position / 8) = limbs(position / 8) | (UInt64(from: bytes(i)) << (8 * (position % 8)));
        }
    }
    limbs
}

/// Limbs as big-endian bytes, 8 per limb, with leading zeros kept.
func bytesFromLimbs(limbs: Array[UInt64]) -> Array[UInt8] {
    var bytes: [UInt8] = [];
    var i = limbs.count - 1;
    while i >= 0 {
        bytes.append(contentsOf: limbs(i).toBytesBigEndian());
        i -= 1;
    }
    bytes
}

/// `b` when `choice` is 1, `a` when it is 0, without branching.
func selectLimbs(a: Array[UInt64], b: Array[UInt64], choice: UInt64) -> Array[UInt64] {
    let mask = bitMask(choice);
    var out = Array[UInt64](repeating: 0, count: a.count);
    for i in 0..<a.count { out(i) = a(i) ^ (mask & (a(i) ^ b(i))); }
    out
}

/// 1 if the two words are equal, else 0. Constant-time.
func wordsAreEqual(a: UInt64, b: UInt64) -> UInt64 {
    let difference = a ^ b;
    // x | -x has bit 63 set exactly when x is nonzero.
    1 ^ ((difference | UInt64.zero.subtractWrapping(difference)) >> 63)
}

/// `a · b + addend` as `a.count + b.count` limbs, by schoolbook
/// multiplication. `addend` has at most that many limbs and the caller
/// knows the total fits. Constant-time.
func multiplyAddLimbs(a: Array[UInt64], b: Array[UInt64], addend: Array[UInt64]) -> Array[UInt64] {
    var out = Array[UInt64](repeating: 0, count: a.count + b.count);
    for i in 0..<addend.count { out(i) = addend(i); }
    for i in 0..<a.count {
        var carry: UInt64 = 0;
        for j in 0..<b.count {
            let (low, high) = multiplyAdd(out(i + j), a(i), b(j), carry);
            out(i + j) = low;
            carry = high;
        }
        // The addend can leave limbs above this row nonzero, so the
        // carry runs to the top every time.
        for k in (i + b.count)..<out.count {
            let (sum, next) = addCarry(out(k), carry, 0);
            out(k) = sum;
            carry = next;
        }
    }
    out
}

/// The size of a number in bits; 0 for zero. The time depends on the
/// result, so only the size of a secret may be public, not its value.
func bitLength(limbs: Array[UInt64]) -> Int64 {
    var i = limbs.count - 1;
    while i >= 0 and limbs(i) == 0 { i -= 1; }
    if i < 0 { return 0; }
    var bits: Int64 = 0;
    var top = limbs(i);
    while top != 0 { top = top >> 1; bits += 1; }
    64 * i + bits
}

/// 1 if every limb is zero, else 0. Constant-time.
func limbsAreZero(a: Array[UInt64]) -> UInt64 {
    var acc: UInt64 = 0;
    for limb in a { acc = acc | limb; }
    // acc | -acc has bit 63 set exactly when acc is nonzero.
    1 ^ ((acc | UInt64.zero.subtractWrapping(acc)) >> 63)
}

/// 1 if the two numbers are equal, else 0. Constant-time.
func limbsAreEqual(a: Array[UInt64], b: Array[UInt64]) -> UInt64 {
    var difference = Array[UInt64](repeating: 0, count: a.count);
    for i in 0..<a.count { difference(i) = a(i) ^ b(i); }
    limbsAreZero(difference)
}

/// 1 if `a < b`, else 0: the borrow out of `a - b`. Constant-time.
func limbsAreLess(a: Array[UInt64], b: Array[UInt64]) -> UInt64 {
    var borrow: UInt64 = 0;
    for i in 0..<a.count {
        let (_, next) = subtractBorrow(a(i), b(i), borrow);
        borrow = next;
    }
    borrow
}

/// An odd modulus with everything precomputed for Montgomery arithmetic.
///
/// Values passed to `multiplied`, `added`, `subtracted` and `power` are
/// in Montgomery form and below the modulus; convert with `encoded` and
/// `decoded`. The modulus itself is treated as public: its size and
/// value shape the loops.
struct Modulus {
    /// The modulus n.
    var limbs: Array[UInt64]
    /// -n⁻¹ mod 2^64, the factor that zeroes the low limb in each
    /// reduction step.
    var negativeInverse: UInt64
    /// R mod n: the Montgomery form of 1.
    var one: Array[UInt64]
    /// R² mod n: multiplying by it converts into Montgomery form.
    var rSquared: Array[UInt64]

    /// The width of every number, in limbs.
    var count: Int64 { self.limbs.count }

    /// Prepares an odd modulus above 1 given as little-endian limbs. The
    /// time depends on its size in bits, and on nothing else.
    init(limbs limbs: Array[UInt64]) {
        self.limbs = limbs;
        // Newton's iteration doubles the correct low bits each round;
        // n is its own inverse mod 8, so five rounds reach 64 bits.
        let two: UInt64 = 2;
        var inverse = limbs(0);
        for _ in 0..<5 {
            inverse = inverse.multiplyWrapping(two.subtractWrapping(limbs(0).multiplyWrapping(inverse)));
        }
        self.negativeInverse = UInt64.zero.subtractWrapping(inverse);

        // R mod n: start from the highest power of two below n, which
        // takes no reduction, and double it modulo n up to R = 2^(64·count).
        let bits = bitLength(limbs);
        let topBit: UInt64 = 1;
        var value = Array[UInt64](repeating: 0, count: limbs.count);
        value((bits - 1) / 64) = topBit << ((bits - 1) % 64);
        for _ in (bits - 1)..<(64 * limbs.count) { value = Modulus.doubled(value, limbs); }
        self.one = value;
        self.rSquared = value;

        // R² mod n is the Montgomery form of R = 2^(64·count): raise the
        // Montgomery form of 2 to that power.
        let montgomeryTwo = Modulus.doubled(value, limbs);
        self.rSquared = self.publicPower(montgomeryTwo, UInt64(truncating: 64 * limbs.count));
    }

    /// A modulus whose Montgomery constants are already known, for a
    /// fixed modulus such as a curve order. The caller vouches for them.
    init(limbs limbs: Array[UInt64], negativeInverse negativeInverse: UInt64, one one: Array[UInt64], rSquared rSquared: Array[UInt64]) {
        self.limbs = limbs;
        self.negativeInverse = negativeInverse;
        self.one = one;
        self.rSquared = rSquared;
    }

    /// Prepares an odd modulus given as big-endian bytes.
    static func fromBytes(bytes: &Slice[UInt8]) -> Modulus {
        Modulus(limbs: limbsFromBytes(bytes, (bytes.count + 7) / 8))
    }

    /// The plain (not Montgomery) number 1 in `count` limbs.
    static func plainOne(count: Int64) -> Array[UInt64] {
        var limbs: [UInt64] = [1];
        while limbs.count < count { limbs.append(0); }
        limbs
    }

    /// `2a mod n` for `a < n`.
    static func doubled(a: Array[UInt64], n: Array[UInt64]) -> Array[UInt64] {
        var shifted = Array[UInt64](repeating: 0, count: a.count);
        var carry: UInt64 = 0;
        for i in 0..<a.count {
            shifted(i) = (a(i) << 1) | carry;
            carry = a(i) >> 63;
        }
        Modulus.reduceOnce(shifted, carry, n);
        shifted
    }

    /// Reduces, in place, a value below 2n given as limbs plus one
    /// overflow bit `high`. The first pass only finds out whether
    /// `value - n` would borrow; the second subtracts n or zero by mask.
    /// Two passes cost less than allocating a scratch array to select from.
    static func reduceOnce(mutating value: Array[UInt64], high: UInt64, n: Array[UInt64]) {
        var borrow: UInt64 = 0;
        for i in 0..<value.count {
            let (_, next) = subtractBorrow(value(i), n(i), borrow);
            borrow = next;
        }
        // Subtract when it doesn't go negative, or when the overflow bit
        // pays for the borrow.
        let mask = bitMask(high | (1 ^ borrow));
        borrow = 0;
        for i in 0..<value.count {
            let (limb, next) = subtractBorrow(value(i), n(i) & mask, borrow);
            value(i) = limb;
            borrow = next;
        }
    }

    /// `(a + b) mod n`.
    func added(a: Array[UInt64], b: Array[UInt64]) -> Array[UInt64] {
        var sum = Array[UInt64](repeating: 0, count: self.count);
        var carry: UInt64 = 0;
        for i in 0..<self.count {
            let (limb, next) = addCarry(a(i), b(i), carry);
            sum(i) = limb;
            carry = next;
        }
        Modulus.reduceOnce(sum, carry, self.limbs);
        sum
    }

    /// `(a - b) mod n`: subtracts, then adds n back if that borrowed.
    func subtracted(a: Array[UInt64], b: Array[UInt64]) -> Array[UInt64] {
        var difference = Array[UInt64](repeating: 0, count: self.count);
        var borrow: UInt64 = 0;
        for i in 0..<self.count {
            let (limb, next) = subtractBorrow(a(i), b(i), borrow);
            difference(i) = limb;
            borrow = next;
        }
        let mask = bitMask(borrow);
        var carry: UInt64 = 0;
        for i in 0..<self.count {
            let (limb, next) = addCarry(difference(i), self.limbs(i) & mask, carry);
            difference(i) = limb;
            carry = next;
        }
        difference
    }

    /// Montgomery multiplication: `a · b · R⁻¹ mod n`. With both
    /// operands in Montgomery form, so is the product. `a` may be any
    /// value below R, which is what lets `encoded` take unreduced input.
    func multiplied(a: Array[UInt64], b: Array[UInt64]) -> Array[UInt64] {
        let count = self.count;
        // The running total is `count` limbs in `t` plus two more above
        // them, kept in locals so `t` can be returned as the result.
        var t = Array[UInt64](repeating: 0, count: count);
        var top: UInt64 = 0;
        for i in 0..<count {
            // t += a · b[i]
            var carry: UInt64 = 0;
            for j in 0..<count {
                let (low, high) = multiplyAdd(t(j), a(j), b(i), carry);
                t(j) = low;
                carry = high;
            }
            let (upper, overflow) = addCarry(top, carry, 0);

            // t = (t + m·n) / 2^64, with m chosen so the low limb is zero.
            let m = t(0).multiplyWrapping(self.negativeInverse);
            let (_, firstCarry) = multiplyAdd(t(0), m, self.limbs(0), 0);
            carry = firstCarry;
            for j in 1..<count {
                let (low, high) = multiplyAdd(t(j), m, self.limbs(j), carry);
                t(j - 1) = low;
                carry = high;
            }
            let (last, overflow2) = addCarry(upper, carry, 0);
            t(count - 1) = last;
            top = overflow.addWrapping(overflow2);
        }
        Modulus.reduceOnce(t, top, self.limbs);
        t
    }

    /// Converts a plain value (any value below R) into Montgomery form,
    /// reducing it mod n on the way.
    func encoded(value: Array[UInt64]) -> Array[UInt64] {
        self.multiplied(value, self.rSquared)
    }

    /// Converts out of Montgomery form to the plain value below n.
    func decoded(value: Array[UInt64]) -> Array[UInt64] {
        self.multiplied(value, Modulus.plainOne(self.count))
    }

    /// The Montgomery form of `value mod n` for a value of any width,
    /// such as a number mod p·q being reduced mod p. Folds the limbs in
    /// from the top, one modulus-width chunk at a time:
    /// `acc = acc · R + chunk`. Constant-time for a fixed width.
    func reduced(wide value: Array[UInt64]) -> Array[UInt64] {
        let count = self.count;
        var acc = Array[UInt64](repeating: 0, count: count);
        var chunks = (value.count + count - 1) / count;
        while chunks > 0 {
            chunks -= 1;
            var chunk = Array[UInt64](repeating: 0, count: count);
            for j in 0..<count {
                let index = chunks * count + j;
                if index < value.count { chunk(j) = value(index); }
            }
            // In Montgomery form, multiplying by R² multiplies the
            // value by R, and `encoded` reduces the chunk on the way in.
            acc = self.added(self.multiplied(acc, self.rSquared), self.encoded(chunk));
        }
        acc
    }

    /// `base^exponent mod n` with `base` in Montgomery form and the
    /// exponent as plain limbs, which may be secret; only its limb count
    /// is public. Fixed 4-bit windows: the sixteen powers base⁰…base¹⁵
    /// are precomputed, then each nibble costs four squarings and one
    /// multiplication by a table entry. The entry is picked by scanning
    /// the whole table and keeping one by mask, and the multiplication
    /// always happens (by base⁰ = 1 for a zero nibble), so neither the
    /// operations nor the memory accesses depend on the exponent.
    func power(base: Array[UInt64], exponent: Array[UInt64]) -> Array[UInt64] {
        // The table is one flat array, entry i at limbs [i·count, (i+1)·count).
        let count = self.count;
        var table: [UInt64] = [];
        table.append(contentsOf: self.one);
        var entry = base;
        for _ in 1..<16 {
            table.append(contentsOf: entry);
            entry = self.multiplied(entry, base);
        }

        var result = self.one;
        var limb = exponent.count - 1;
        while limb >= 0 {
            var shift: Int64 = 60;
            while shift >= 0 {
                for _ in 0..<4 { result = self.multiplied(result, result); }
                let nibble = (exponent(limb) >> shift) & 0x0f;
                for j in 0..<count { entry(j) = 0; }
                for i in 0..<16 {
                    let mask = bitMask(wordsAreEqual(UInt64(truncating: i), nibble));
                    for j in 0..<count { entry(j) = entry(j) | (table(i * count + j) & mask); }
                }
                result = self.multiplied(result, entry);
                shift -= 4;
            }
            limb -= 1;
        }
        result
    }

    /// `base^exponent mod n` for a **public** exponent, such as RSA's e.
    /// Plain square-and-multiply: the sequence of operations follows the
    /// exponent's bits, so it must never be given a secret one.
    func publicPower(base: Array[UInt64], exponent: UInt64) -> Array[UInt64] {
        var result = self.one;
        var bit = bitLength([exponent]) - 1;
        while bit >= 0 {
            result = self.multiplied(result, result);
            if (exponent >> bit) & 1 == 1 { result = self.multiplied(result, base); }
            bit -= 1;
        }
        result
    }

    /// The inverse of `value` (Montgomery form) for a **prime** modulus,
    /// as `value^(n-2)` by Fermat's little theorem. Zero maps to zero.
    func inverted(value: Array[UInt64]) -> Array[UInt64] {
        var exponent = self.limbs;
        // n is odd and at least 3, so subtracting 2 only borrows out of
        // the low limb when it is 1.
        var borrow: UInt64 = 2;
        for i in 0..<exponent.count {
            let (limb, next) = subtractBorrow(exponent(i), borrow, 0);
            exponent(i) = limb;
            borrow = next;
        }
        self.power(value, exponent)
    }
}
