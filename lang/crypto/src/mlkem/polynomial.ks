module crypto.mlkem

import crypto.digest.(SHAKE128, SHAKE256)

// Arithmetic on polynomials with 256 coefficients modulo q = 3329 and
// X²⁵⁶ + 1 (FIPS 203 §4). Coefficients are always kept in 0..<q. Nothing
// here branches on a coefficient or uses one as an index; only the sampling
// of the public matrix takes a variable amount of time.

/// The modulus q.
let modulusQ: UInt32 = 3329;

/// `value` mod q, for any value up to (q - 1)² + 2q.
func reduceProduct(value: UInt32) -> UInt32 {
    // The quotient, from q's reciprocal scaled by 2³⁶. It is exact over
    // that range.
    let quotient = (UInt64(from: value).multiplyWrapping(20642679)) >> 36;
    value.subtractWrapping(UInt32(truncating: quotient).multiplyWrapping(modulusQ))
}

/// `value` mod q, for a value below 2q.
func reduceOnce(value: UInt32) -> UInt32 {
    let less = value.subtractWrapping(modulusQ);
    // All ones if the subtraction went below zero.
    let borrowed = UInt32.zero.subtractWrapping(less >> 31);
    less.addWrapping(borrowed & modulusQ)
}

/// The powers of ζ = 17 that the transform needs: ζ^BitRev₇(i) mod q.
func zetaPowers() -> Array[UInt32] {
    [
        1, 1729, 2580, 3289, 2642, 630, 1897, 848, 1062, 1919, 193, 797, 2786, 3260, 569, 1746,
        296, 2447, 1339, 1476, 3046, 56, 2240, 1333, 1426, 2094, 535, 2882, 2393, 2879, 1974, 821,
        289, 331, 3253, 1756, 1197, 2304, 2277, 2055, 650, 1977, 2513, 632, 2865, 33, 1320, 1915,
        2319, 1435, 807, 452, 1438, 2868, 1534, 2402, 2647, 2617, 1481, 648, 2474, 3110, 1227, 910,
        17, 2761, 583, 2649, 1637, 723, 2288, 1100, 1409, 2662, 3281, 233, 756, 2156, 3015, 3050,
        1703, 1651, 2789, 1789, 1847, 952, 1461, 2687, 939, 2308, 2437, 2388, 733, 2337, 268, 641,
        1584, 2298, 2037, 3220, 375, 2549, 2090, 1645, 1063, 319, 2773, 757, 2099, 561, 2466, 2594,
        2804, 1092, 403, 1026, 1143, 2150, 2775, 886, 1722, 1212, 1874, 1029, 2110, 2935, 885, 2154
    ]
}

/// A polynomial, or its number-theoretic transform: which one is up to the
/// code that holds it.
struct Polynomial {
    var coefficients: Array[UInt32];

    init() { self.coefficients = Array[UInt32](repeating: 0, count: 256); }

    init(coefficients coefficients: Array[UInt32]) { self.coefficients = coefficients; }

    mutating func add(other: Polynomial) {
        for i in 0..<256 {
            self.coefficients(i) = reduceOnce(self.coefficients(i).addWrapping(other.coefficients(i)));
        }
    }

    mutating func subtract(other: Polynomial) {
        for i in 0..<256 {
            self.coefficients(i) = reduceOnce(self.coefficients(i).addWrapping(modulusQ).subtractWrapping(other.coefficients(i)));
        }
    }

    /// NTT (algorithm 9).
    mutating func transform(zetas: &Slice[UInt32]) {
        var next: Int64 = 1;
        var length: Int64 = 128;
        while length >= 2 {
            var start: Int64 = 0;
            while start < 256 {
                let zeta = zetas(next);
                next += 1;
                for j in start..<(start + length) {
                    let a = self.coefficients(j);
                    let b = reduceProduct(zeta.multiplyWrapping(self.coefficients(j + length)));
                    self.coefficients(j) = reduceOnce(a.addWrapping(b));
                    self.coefficients(j + length) = reduceOnce(a.addWrapping(modulusQ).subtractWrapping(b));
                }
                start += 2 * length;
            }
            length = length / 2;
        }
    }

    /// NTT⁻¹ (algorithm 10).
    mutating func invertTransform(zetas: &Slice[UInt32]) {
        var next: Int64 = 127;
        var length: Int64 = 2;
        while length <= 128 {
            var start: Int64 = 0;
            while start < 256 {
                let zeta = zetas(next);
                next -= 1;
                for j in start..<(start + length) {
                    let a = self.coefficients(j);
                    let b = self.coefficients(j + length);
                    self.coefficients(j) = reduceOnce(a.addWrapping(b));
                    self.coefficients(j + length) = reduceProduct(zeta.multiplyWrapping(reduceOnce(b.addWrapping(modulusQ).subtractWrapping(a))));
                }
                start += 2 * length;
            }
            length = length * 2;
        }
        // 3303 = 128⁻¹ mod q.
        for j in 0..<256 { self.coefficients(j) = reduceProduct(self.coefficients(j).multiplyWrapping(3303)); }
    }

    /// Adds the product of two transforms (algorithms 11 and 12): 128
    /// products modulo X² - γ.
    mutating func addProduct(a: Polynomial, b: Polynomial, zetas: &Slice[UInt32]) {
        for pair in 0..<128 {
            let i = 2 * pair;
            let a0 = a.coefficients(i);
            let a1 = a.coefficients(i + 1);
            let b0 = b.coefficients(i);
            let b1 = b.coefficients(i + 1);
            let zeta = zetas(64 + pair / 2);
            let gamma = if pair % 2 == 0 { zeta } else { modulusQ - zeta };
            let high = reduceProduct(a1.multiplyWrapping(b1));
            let low = reduceProduct(a0.multiplyWrapping(b0)).addWrapping(self.coefficients(i));
            self.coefficients(i) = reduceProduct(low.addWrapping(high.multiplyWrapping(gamma)));
            let cross = reduceProduct(a0.multiplyWrapping(b1)).addWrapping(self.coefficients(i + 1));
            self.coefficients(i + 1) = reduceProduct(cross.addWrapping(a1.multiplyWrapping(b0)));
        }
    }

    /// SampleNTT (algorithm 7): the matrix entry for the seed ρ and its
    /// position. The input is public, so the time may vary.
    static func sampledUniformly(seed: &Slice[UInt8], column: Int64, row: Int64) -> Polynomial {
        var shake = SHAKE128();
        shake.update(seed);
        shake.update([UInt8(truncating: column), UInt8(truncating: row)]);
        var stream = shake.reader();
        var out: [UInt32] = [];
        out.reserveCapacity(256);
        while out.count < 256 {
            let block = stream.read(count: 168);
            for group in 0..<56 {
                let b0 = UInt32(from: block(3 * group));
                let b1 = UInt32(from: block(3 * group + 1));
                let b2 = UInt32(from: block(3 * group + 2));
                let d1 = b0 | ((b1 & 15) << 8);
                let d2 = (b1 >> 4) | (b2 << 4);
                if d1 < modulusQ and out.count < 256 { out.append(d1); }
                if d2 < modulusQ and out.count < 256 { out.append(d2); }
            }
        }
        Polynomial(coefficients: out)
    }

    /// SamplePolyCBD with η = 2 (algorithm 8): small coefficients from
    /// PRF(seed, counter).
    static func sampledSmall(seed: &Slice[UInt8], counter: Int64) -> Polynomial {
        var shake = SHAKE256();
        shake.update(seed);
        shake.update([UInt8(truncating: counter)]);
        var stream = shake.reader();
        let bytes = stream.read(count: 128);
        var out = Polynomial();
        for i in 0..<256 {
            let bits = UInt32(from: bytes(i / 2)) >> (4 * (i % 2));
            let plus = (bits & 1) + ((bits >> 1) & 1);
            let minus = ((bits >> 2) & 1) + ((bits >> 3) & 1);
            out.coefficients(i) = reduceOnce(plus.addWrapping(modulusQ).subtractWrapping(minus));
        }
        out
    }

    /// Appends the coefficients as `width`-bit numbers (ByteEncode,
    /// algorithm 5), least significant bit first.
    func encode(width: Int64, mutating out: Array[UInt8]) {
        var held: UInt32 = 0;
        var count: Int64 = 0;
        for i in 0..<256 {
            held = held | (self.coefficients(i) << count);
            count += width;
            while count >= 8 {
                out.append(UInt8(truncating: held));
                held = held >> 8;
                count -= 8;
            }
        }
    }

    /// Reads 256 `width`-bit numbers (ByteDecode, algorithm 6), without
    /// reducing them mod q.
    static func decoding(bytes: &Slice[UInt8], width: Int64) -> Polynomial {
        var out = Polynomial();
        let mask = (UInt32.one << width) - 1;
        var held: UInt32 = 0;
        var count: Int64 = 0;
        var next: Int64 = 0;
        for i in 0..<256 {
            while count < width {
                held = held | (UInt32(from: bytes(next)) << count);
                next += 1;
                count += 8;
            }
            out.coefficients(i) = held & mask;
            held = held >> width;
            count -= width;
        }
        out
    }

    /// Compress: every coefficient x becomes ⌈2ʷ/q · x⌋ mod 2ʷ. Division
    /// takes a variable time on some processors, so this multiplies by the
    /// reciprocal, which is exact for the widths in use (1, 4, 5, 10, 11).
    func compressed(width: Int64) -> Polynomial {
        var out = Polynomial();
        let mask = (UInt64.one << width) - 1;
        for i in 0..<256 {
            let scaled = (UInt64(from: self.coefficients(i)) << width) + 1664;
            out.coefficients(i) = UInt32(truncating: (scaled.multiplyWrapping(20642679) >> 36) & mask);
        }
        out
    }

    /// Decompress: ⌈q/2ʷ · x⌋.
    func decompressed(width: Int64) -> Polynomial {
        var out = Polynomial();
        let half = UInt32.one << (width - 1);
        for i in 0..<256 {
            out.coefficients(i) = (self.coefficients(i).multiplyWrapping(modulusQ) + half) >> width;
        }
        out
    }
}
