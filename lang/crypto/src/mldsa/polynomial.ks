module crypto.mldsa

import crypto.digest.(SHAKE128, SHAKE256)

// Arithmetic on polynomials with 256 coefficients modulo q = 8380417 and
// X²⁵⁶ + 1 (FIPS 204 §7). Coefficients are always kept in 0..<q, so a
// negative number x is held as x + q. Nothing here branches on a
// coefficient or uses one as an index, except where a comment says why that
// is fine.

/// The modulus q = 2²³ - 2¹³ + 1.
let modulusQ: UInt32 = 8380417;

/// `a · b · 2⁻³²` mod q (Montgomery multiplication), for a and b below q.
func multiplyReduced(a: UInt32, b: UInt32) -> UInt32 {
    let product = UInt64(from: a).multiplyWrapping(UInt64(from: b));
    // 4236238847 = -q⁻¹ mod 2³². The sum is a multiple of 2³².
    let factor = UInt32(truncating: product).multiplyWrapping(4236238847);
    let sum = product.addWrapping(UInt64(from: factor).multiplyWrapping(UInt64(from: modulusQ)));
    reduceOnce(UInt32(truncating: sum >> 32))
}

/// `value` mod q, for a value below 2q.
func reduceOnce(value: UInt32) -> UInt32 {
    let less = value.subtractWrapping(modulusQ);
    // All ones if the subtraction went below zero.
    let borrowed = UInt32.zero.subtractWrapping(less >> 31);
    less.addWrapping(borrowed & modulusQ)
}

/// `a - b` mod q.
func subtractReduced(a: UInt32, b: UInt32) -> UInt32 { reduceOnce(a.addWrapping(modulusQ).subtractWrapping(b)) }

/// All ones if a < b, else 0, for values below 2³¹.
func maskIfLess(a: UInt32, b: UInt32) -> UInt32 { UInt32.zero.subtractWrapping(a.subtractWrapping(b) >> 31) }

/// The powers of ζ = 1753 that the transform needs, times 2³²:
/// ζ^BitRev₈(i) · 2³² mod q.
func zetaPowers() -> Array[UInt32] {
    [
        4193792, 25847, 5771523, 7861508, 237124, 7602457, 7504169, 466468,
        1826347, 2353451, 8021166, 6288512, 3119733, 5495562, 3111497, 2680103,
        2725464, 1024112, 7300517, 3585928, 7830929, 7260833, 2619752, 6271868,
        6262231, 4520680, 6980856, 5102745, 1757237, 8360995, 4010497, 280005,
        2706023, 95776, 3077325, 3530437, 6718724, 4788269, 5842901, 3915439,
        4519302, 5336701, 3574422, 5512770, 3539968, 8079950, 2348700, 7841118,
        6681150, 6736599, 3505694, 4558682, 3507263, 6239768, 6779997, 3699596,
        811944, 531354, 954230, 3881043, 3900724, 5823537, 2071892, 5582638,
        4450022, 6851714, 4702672, 5339162, 6927966, 3475950, 2176455, 6795196,
        7122806, 1939314, 4296819, 7380215, 5190273, 5223087, 4747489, 126922,
        3412210, 7396998, 2147896, 2715295, 5412772, 4686924, 7969390, 5903370,
        7709315, 7151892, 8357436, 7072248, 7998430, 1349076, 1852771, 6949987,
        5037034, 264944, 508951, 3097992, 44288, 7280319, 904516, 3958618,
        4656075, 8371839, 1653064, 5130689, 2389356, 8169440, 759969, 7063561,
        189548, 4827145, 3159746, 6529015, 5971092, 8202977, 1315589, 1341330,
        1285669, 6795489, 7567685, 6940675, 5361315, 4499357, 4751448, 3839961,
        2091667, 3407706, 2316500, 3817976, 5037939, 2244091, 5933984, 4817955,
        266997, 2434439, 7144689, 3513181, 4860065, 4621053, 7183191, 5187039,
        900702, 1859098, 909542, 819034, 495491, 6767243, 8337157, 7857917,
        7725090, 5257975, 2031748, 3207046, 4823422, 7855319, 7611795, 4784579,
        342297, 286988, 5942594, 4108315, 3437287, 5038140, 1735879, 203044,
        2842341, 2691481, 5790267, 1265009, 4055324, 1247620, 2486353, 1595974,
        4613401, 1250494, 2635921, 4832145, 5386378, 1869119, 1903435, 7329447,
        7047359, 1237275, 5062207, 6950192, 7929317, 1312455, 3306115, 6417775,
        7100756, 1917081, 5834105, 7005614, 1500165, 777191, 2235880, 3406031,
        7838005, 5548557, 6709241, 6533464, 5796124, 4656147, 594136, 4603424,
        6366809, 2432395, 2454455, 8215696, 1957272, 3369112, 185531, 7173032,
        5196991, 162844, 1616392, 3014001, 810149, 1652634, 4686184, 6581310,
        5341501, 3523897, 3866901, 269760, 2213111, 7404533, 1717735, 472078,
        7953734, 1723600, 6577327, 1910376, 6712985, 7276084, 8119771, 4546524,
        5441381, 6144432, 7959518, 6094090, 183443, 7403526, 1612842, 4834730,
        7826001, 3919660, 8332111, 7018208, 3937738, 1400424, 7534263, 1976782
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
        for i in 0..<256 { self.coefficients(i) = subtractReduced(self.coefficients(i), other.coefficients(i)); }
    }

    /// NTT (algorithm 41).
    mutating func transform(zetas: &Slice[UInt32]) {
        var next: Int64 = 1;
        var length: Int64 = 128;
        while length >= 1 {
            var start: Int64 = 0;
            while start < 256 {
                let zeta = zetas(next);
                next += 1;
                for j in start..<(start + length) {
                    let a = self.coefficients(j);
                    let b = multiplyReduced(zeta, self.coefficients(j + length));
                    self.coefficients(j) = reduceOnce(a.addWrapping(b));
                    self.coefficients(j + length) = subtractReduced(a, b);
                }
                start += 2 * length;
            }
            length = length / 2;
        }
    }

    /// NTT⁻¹ (algorithm 42) of a sum of products made by `addProduct`: it
    /// also removes the factor 2⁻³² that those have.
    mutating func invertTransform(zetas: &Slice[UInt32]) {
        var next: Int64 = 255;
        var length: Int64 = 1;
        while length <= 128 {
            var start: Int64 = 0;
            while start < 256 {
                let zeta = zetas(next);
                next -= 1;
                for j in start..<(start + length) {
                    let a = self.coefficients(j);
                    let b = self.coefficients(j + length);
                    self.coefficients(j) = reduceOnce(a.addWrapping(b));
                    self.coefficients(j + length) = multiplyReduced(zeta, subtractReduced(b, a));
                }
                start += 2 * length;
            }
            length = length * 2;
        }
        // 41978 = 256⁻¹ · 2⁶⁴ mod q.
        for j in 0..<256 { self.coefficients(j) = multiplyReduced(self.coefficients(j), 41978); }
    }

    /// Adds the product of two transforms, times 2⁻³².
    mutating func addProduct(a: Polynomial, b: Polynomial) {
        for i in 0..<256 {
            self.coefficients(i) = reduceOnce(self.coefficients(i).addWrapping(multiplyReduced(a.coefficients(i), b.coefficients(i))));
        }
    }

    /// The product of two transforms, as an ordinary polynomial.
    static func product(a: Polynomial, b: Polynomial, zetas: &Slice[UInt32]) -> Polynomial {
        var out = Polynomial();
        out.addProduct(a, b);
        out.invertTransform(zetas);
        out
    }

    /// Whether every coefficient, taken between -q/2 and q/2, is below
    /// `bound` in size. Only the answer depends on the values, not the time.
    func isBelow(bound: UInt32) -> Bool {
        var outside: UInt32 = 0;
        for x in self.coefficients {
            let negated = modulusQ - x;
            let size = x ^ ((x ^ negated) & maskIfLess(negated, x));
            outside = outside | !maskIfLess(size, bound);
        }
        outside == 0
    }

    /// RejNTTPoly (algorithm 30): the matrix entry for the seed ρ and its
    /// position. The input is public, so the time may vary.
    static func sampledUniformly(seed: &Slice[UInt8], column: Int64, row: Int64) -> Polynomial {
        let position: [UInt8] = [UInt8(truncating: column), UInt8(truncating: row)];
        var shake = SHAKE128();
        shake.update(seed);
        shake.update(position);
        var stream = shake.reader();
        var out: [UInt32] = [];
        out.reserveCapacity(256);
        while out.count < 256 {
            let block = stream.read(count: 168);
            for group in 0..<56 {
                let value = UInt32(from: block(3 * group)) | (UInt32(from: block(3 * group + 1)) << 8)
                    | (UInt32(from: block(3 * group + 2) & 0x7f) << 16);
                if value < modulusQ and out.count < 256 { out.append(value); }
            }
        }
        Polynomial(coefficients: out)
    }

    /// RejBoundedPoly (algorithm 31): secret coefficients between -η and η,
    /// for η = 2 or 4. The time tells which half-bytes were thrown away,
    /// which says nothing about the ones that were kept.
    static func sampledSmall(seed: &Slice[UInt8], counter: Int64, bound: UInt32) -> Polynomial {
        var shake = SHAKE256();
        shake.update(seed);
        shake.update(UInt16(truncating: counter).toBytesLittleEndian());
        var stream = shake.reader();
        var out: [UInt32] = [];
        out.reserveCapacity(256);
        let limit: UInt32 = if bound == 2 { 15 } else { 9 };
        while out.count < 256 {
            for byte in stream.read(count: 136) {
                for half in [UInt32(from: byte) & 15, UInt32(from: byte) >> 4] {
                    if half >= limit or out.count == 256 { continue; }
                    // half mod 5, without a division.
                    let value = if bound == 2 { half - 5 * ((half * 205) >> 10) } else { half };
                    out.append(subtractReduced(bound, value));
                }
            }
        }
        Polynomial(coefficients: out)
    }

    /// One polynomial of ExpandMask (algorithm 34), with coefficients
    /// between -γ₁ + 1 and γ₁, where γ₁ = 2^(width - 1).
    static func sampledMask(seed: &Slice[UInt8], counter: Int64, width: Int64) -> Polynomial {
        var shake = SHAKE256();
        shake.update(seed);
        shake.update(UInt16(truncating: counter).toBytesLittleEndian());
        var stream = shake.reader();
        Polynomial.decoding(stream.read(count: 32 * width), width, below: UInt32.one << (width - 1))
    }

    /// SampleInBall (algorithm 29): the challenge, with `weight`
    /// coefficients of ±1 and the rest 0. It is made from a hash that ends
    /// up in the signature, so it isn't secret.
    static func sampledChallenge(seed: &Slice[UInt8], weight: Int64) -> Polynomial {
        var shake = SHAKE256();
        shake.update(seed);
        var stream = shake.reader();
        let signs = stream.read(count: 8);
        var out = Polynomial();
        for step in 0..<weight {
            let i = 256 - weight + step;
            var j = Int64(from: stream.read(count: 1)(0));
            while j > i { j = Int64(from: stream.read(count: 1)(0)); }
            out.coefficients(i) = out.coefficients(j);
            let negative = (signs(step / 8) >> (step % 8)) & 1 == 1;
            out.coefficients(j) = if negative { modulusQ - 1 } else { 1 };
        }
        out
    }

    /// Appends the coefficients as `width`-bit numbers (SimpleBitPack,
    /// algorithm 16), least significant bit first.
    func encode(width: Int64, mutating out: Array[UInt8]) {
        var held: UInt32 = 0;
        var count: Int64 = 0;
        for x in self.coefficients {
            held = held | (x << count);
            count += width;
            while count >= 8 {
                out.append(UInt8(truncating: held));
                held = held >> 8;
                count -= 8;
            }
        }
    }

    /// Appends `upper - x` for every coefficient x (BitPack, algorithm 17).
    func encode(width: Int64, below upper: UInt32, mutating out: Array[UInt8]) {
        var flipped = Polynomial();
        for i in 0..<256 { flipped.coefficients(i) = subtractReduced(upper, self.coefficients(i)); }
        flipped.encode(width, out);
    }

    /// Reads 256 `width`-bit numbers (SimpleBitUnpack, algorithm 18).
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

    /// Reads what `encode(_, below: upper)` wrote (BitUnpack, algorithm 19).
    static func decoding(bytes: &Slice[UInt8], width: Int64, below upper: UInt32) -> Polynomial {
        var out = Polynomial.decoding(bytes, width);
        for i in 0..<256 { out.coefficients(i) = subtractReduced(upper, out.coefficients(i)); }
        out
    }

    /// Power2Round (algorithm 35): splits every x into x₁ · 2¹³ + x₀ and
    /// returns both parts.
    func splitAtBit13() -> (Polynomial, Polynomial) {
        var high = Polynomial();
        var low = Polynomial();
        for i in 0..<256 {
            let x = self.coefficients(i);
            let upper = (x + 4095) >> 13;
            high.coefficients(i) = upper;
            low.coefficients(i) = subtractReduced(x, upper << 13);
        }
        (high, low)
    }

    /// Decompose (algorithm 36): splits every x into x₁ · 2γ₂ + x₀, with x₀
    /// between -γ₂ and γ₂, and returns both parts. γ₂ is (q - 1)/88 if
    /// `coarse`, else (q - 1)/32.
    func split(coarse coarse: Bool) -> (Polynomial, Polynomial) {
        var high = Polynomial();
        var low = Polynomial();
        for i in 0..<256 {
            let x = self.coefficients(i);
            // x / 2γ₂, rounded, by multiplying with a reciprocal that is
            // exact for all x below q. The topmost value wraps to 0.
            var upper = (x + 127) >> 7;
            if coarse {
                upper = (upper * 11275 + 8388608) >> 24;
                upper = upper & maskIfLess(upper, 44);
                low.coefficients(i) = subtractReduced(x, upper * 190464);
            } else {
                upper = ((upper * 1025 + 2097152) >> 22) & 15;
                low.coefficients(i) = subtractReduced(x, upper * 523776);
            }
            high.coefficients(i) = upper;
        }
        (high, low)
    }
}
