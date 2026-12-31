module crypto.rsa

import crypto.bytes.(bitMask)
import crypto.error.(CryptoError)
import crypto.modular.(Modulus, addCarry, subtractBorrow, multiplyAdd, limbsFromBytes, bytesFromLimbs, limbsAreEqual, limbsAreLess, bitLength, multiplyAddLimbs)
import crypto.random.(randomBytes)

// RSA key generation (FIPS 186-5 §A.1.3, with probable primes).
//
// The secret numbers are only ever combined by constant-time code. What
// does show in the timing is how many candidates were thrown away before
// each prime, and those have nothing to do with the prime that was kept.

extend RSAPrivateKey {
    /// Generates a key with a modulus of `bitCount` bits and the public
    /// exponent 65537. The default matches the 128-bit security of the
    /// other algorithms here; 2048 is the common minimum.
    ///
    /// Throws `.InvalidLength` unless `bitCount` is an even number from
    /// 2048 to 16384. This takes from a fraction of a second to several
    /// seconds: the time to find a prime varies a lot, and grows with
    /// about the fourth power of the size. Where the format allows it,
    /// `Ed25519PrivateKey.random()` is instant.
    ///
    /// # Examples
    ///
    /// ```
    /// let key = try RSAPrivateKey.random();
    /// let pem = key.pemRepresentation;
    /// ```
    public static func random(bitCount bitCount: Int64 = 3072) -> RSAPrivateKey throws CryptoError {
        if bitCount < RSAPublicKey.minimumBitCount or bitCount > RSAPublicKey.maximumBitCount { throw CryptoError.InvalidLength; }
        if bitCount % 2 != 0 { throw CryptoError.InvalidLength; }

        let primes = SmallPrimes();
        let p = primes.randomPrime(bitCount / 2);
        var q = primes.randomPrime(bitCount / 2);
        // Primes too close together let Fermat's method factor n. This
        // all but never repeats.
        while not areFarApart(p, q, bitCount / 2 - 100) { q = primes.randomPrime(bitCount / 2); }

        // p and q are odd, so subtracting 1 clears the low bit.
        var p1 = p;
        p1(0) = p1(0) ^ 1;
        var q1 = q;
        q1(0) = q1(0) ^ 1;
        let empty = Array[UInt64]();
        let pModulus = Modulus(limbs: p);

        var values: [Array[UInt8]] = [];
        values.append(bytesFromLimbs(multiplyAddLimbs(p, q, empty)));
        values.append([0x01, 0x00, 0x01]);
        // d is the inverse of e mod (p-1)(q-1), and dP and dQ are d
        // reduced, which are the inverses of e mod p-1 and mod q-1.
        values.append(bytesFromLimbs(inverseOfExponent(multiplyAddLimbs(p1, q1, empty))));
        values.append(bytesFromLimbs(p));
        values.append(bytesFromLimbs(q));
        values.append(bytesFromLimbs(inverseOfExponent(p1)));
        values.append(bytesFromLimbs(inverseOfExponent(q1)));
        let qInverse = pModulus.decoded(pModulus.inverted(pModulus.reduced(wide: q)));
        values.append(bytesFromLimbs(qInverse));
        return RSAPrivateKey.assembling(values);
    }
}

/// Whether |a - b| has more than `bits` bits.
func areFarApart(a: Array[UInt64], b: Array[UInt64], bits: Int64) -> Bool {
    let (high, low) = if limbsAreLess(a, b) == 1 { (b, a) } else { (a, b) };
    var difference = high;
    var borrow: UInt64 = 0;
    for i in 0..<high.count {
        let (limb, next) = subtractBorrow(high(i), low(i), borrow);
        difference(i) = limb;
        borrow = next;
    }
    bitLength(difference) > bits
}

/// `value mod divisor` in constant time, for a divisor from 2 to 2³²-1.
/// Processors take longer to divide some numbers than others, so this
/// multiplies by the reciprocal instead (Barrett reduction).
func remainder(value: Array[UInt64], divisor: UInt64) -> UInt64 {
    let reciprocal = (!UInt64.zero) / divisor;
    var rest: UInt64 = 0;
    var i = value.count - 1;
    while i >= 0 {
        for half in [value(i) >> 32, value(i) & 0xffffffff] {
            // rest < 2³², so x fits 64 bits. The estimated quotient is at
            // most one too small.
            let x = (rest << 32) | half;
            let (_, quotient) = x.multiplyFull(reciprocal);
            let r = x.subtractWrapping(quotient.multiplyWrapping(divisor));
            let (reduced, borrow) = subtractBorrow(r, divisor, 0);
            rest = reduced.addWrapping(divisor & bitMask(borrow));
        }
        i -= 1;
    }
    rest
}

/// The inverse of e = 65537 modulo an even `modulus` that is coprime to
/// e, in constant time.
///
/// With t = -modulus⁻¹ mod e, the number modulus·t + 1 is a multiple of
/// e, and dividing it by e gives the inverse: it is below the modulus,
/// and e times it is 1 more than a multiple of the modulus.
func inverseOfExponent(modulus: Array[UInt64]) -> Array[UInt64] {
    let e: UInt64 = 65537;
    // e is prime, so the inverse mod e is the (e-2)th power, with the
    // public exponent e - 2 = 0xffff. The products stay below 2³⁴.
    let rest = remainder(modulus, e);
    var inverse: UInt64 = 1;
    for _ in 0..<16 {
        inverse = remainder([inverse * inverse], e);
        inverse = remainder([inverse * rest], e);
    }
    let t = e - inverse;
    var numerator = multiplyAddLimbs(modulus, [t], [1]);

    // Exact division from the low end: each quotient limb is the one that
    // cancels the numerator's lowest remaining limb.
    var eInverse: UInt64 = 1;
    let two: UInt64 = 2;
    // Each round doubles the number of correct low bits, from 16 up.
    for _ in 0..<3 { eInverse = eInverse.multiplyWrapping(two.subtractWrapping(e.multiplyWrapping(eInverse))); }
    var quotient: [UInt64] = [];
    var carry: UInt64 = 0;
    for i in 0..<modulus.count {
        let (limb, borrow) = subtractBorrow(numerator(i), carry, 0);
        let digit = limb.multiplyWrapping(eInverse);
        let (_, high) = digit.multiplyFull(e);
        quotient.append(digit);
        carry = high.addWrapping(borrow);
    }
    quotient
}

/// The odd primes below 2048, multiplied together in groups that fit 32
/// bits, to rule out most candidates cheaply.
struct SmallPrimes {
    var primes: Array[UInt64]
    /// Products of consecutive primes, each with the index just past its
    /// last prime.
    var products: Array[(UInt64, Int64)]

    init() {
        var primes: [UInt64] = [];
        var candidate: UInt64 = 3;
        while candidate < 2048 {
            var isPrime = true;
            for prime in primes {
                if prime * prime > candidate { break; }
                if candidate % prime == 0 { isPrime = false; break; }
            }
            if isPrime { primes.append(candidate); }
            candidate += 2;
        }
        var products: [(UInt64, Int64)] = [];
        var product: UInt64 = 1;
        for i in 0..<primes.count {
            if product * primes(i) > 0xffffffff {
                products.append((product, i));
                product = 1;
            }
            product = product * primes(i);
        }
        products.append((product, primes.count));
        self.primes = primes;
        self.products = products;
    }

    /// Whether any of the primes divides `candidate`. Stops at the first,
    /// which only says something about a candidate that is thrown away.
    func divide(candidate: Array[UInt64]) -> Bool {
        var start: Int64 = 0;
        for (product, end) in self.products {
            let rest = remainder(candidate, product);
            for i in start..<end {
                if remainder([rest], self.primes(i)) == 0 { return true; }
            }
            start = end;
        }
        false
    }

    /// A random prime of exactly `bits` bits, as limbs.
    ///
    /// The top two bits are set, so that the product of two has exactly
    /// twice as many bits. It is 3 mod 4, which makes the primality test a
    /// single exponentiation, and p-1 is coprime to 65537.
    func randomPrime(bits: Int64) -> Array[UInt64] {
        let count = (bits + 63) / 64;
        loop {
            var candidate = limbsFromBytes(randomBytes(count: 8 * count), count);
            let top = (bits - 1) % 64;
            candidate(count - 1) = candidate(count - 1) & ((!UInt64.zero) >> (63 - top));
            setBit(candidate, bits - 1);
            setBit(candidate, bits - 2);
            candidate(0) = candidate(0) | 3;
            if self.divide(candidate) { continue; }
            if remainder(candidate, 65537) == 1 { continue; }
            if isProbablePrime(candidate) { return candidate; }
        }
    }
}

func setBit(mutating limbs: Array[UInt64], bit: Int64) {
    let one: UInt64 = 1;
    limbs(bit / 64) = limbs(bit / 64) | (one << (bit % 64));
}

/// `value` without its factors of two, and how many there were. For an
/// even number above 0.
func withoutTwos(value: Array[UInt64]) -> (Array[UInt64], Int64) {
    var shift: Int64 = 0;
    while (value(shift / 64) >> (shift % 64)) & 1 == 0 { shift += 1; }
    var odd = Array[UInt64](repeating: 0, count: value.count);
    for i in 0..<(value.count - shift / 64) {
        let from = i + shift / 64;
        let above: UInt64 = if from + 1 < value.count and shift % 64 > 0 { value(from + 1) << (64 - shift % 64) } else { 0 };
        odd(i) = (value(from) >> (shift % 64)) | above;
    }
    (odd, shift)
}

/// The Miller-Rabin test: with n - 1 = 2^s·m and m odd, n is probably prime
/// if for random b, b^m is 1 or squaring it fewer than s times gives -1.
///
/// Eight rounds are more than FIPS 186-5 asks (table B.1: four or five
/// from 1024 bits up) for an error below 2⁻¹²⁸ on random candidates, and
/// let a number chosen to deceive pass one time in 65,536 at most. The test
/// stops at the first failure and otherwise takes the same time for every
/// n with the same s, which is 1 for the primes generated here.
func isProbablePrime(n: Array[UInt64]) -> Bool {
    let modulus = Modulus(limbs: n);
    let zero = Array[UInt64](repeating: 0, count: n.count);
    let minusOne = modulus.subtracted(zero, modulus.one);
    // n is odd, so subtracting 1 clears the low bit.
    var even = n;
    even(0) = even(0) ^ 1;
    let (m, s) = withoutTwos(even);
    for _ in 0..<8 {
        // Twice the width keeps the bias of the reduction negligible. A
        // base of 0, 1 or -1 says nothing, and never comes up in practice.
        let base = modulus.reduced(wide: limbsFromBytes(randomBytes(count: 16 * n.count), 2 * n.count));
        var power = modulus.power(base, m);
        var passes = limbsAreEqual(power, modulus.one) | limbsAreEqual(power, minusOne);
        for _ in 1..<s {
            power = modulus.multiplied(power, power);
            passes = passes | limbsAreEqual(power, minusOne);
        }
        if passes != 1 { return false; }
    }
    true
}
