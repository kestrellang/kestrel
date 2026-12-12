module crypto.curve25519

import crypto.bytes.(bitMask)

// Arithmetic in GF(2^255 - 19), the field under Ed25519 and X25519.
//
// An element is ten limbs in radix 2^25.5: even limbs hold 26 bits, odd
// limbs 25, so limb i has weight 2^ceil(25.5 i). Every operation ends in
// `carried`, which leaves each limb at most a hair over its width; that
// keeps all ten-term product sums in `multiplied` below 2^61, so the
// arithmetic never overflows a `UInt64` and needs no 128-bit multiply.
// (The layout follows curve25519-dalek's 32-bit backend.)
//
// Nothing here branches or indexes on a limb's value: selection is by
// mask (`selected`), so the timing doesn't depend on secret data.

let mask26: UInt64 = 0x3ffffff
let mask25: UInt64 = 0x1ffffff

/// An element of GF(2^255 - 19). Internal to the package.
struct FieldElement {
    var l0: UInt64
    var l1: UInt64
    var l2: UInt64
    var l3: UInt64
    var l4: UInt64
    var l5: UInt64
    var l6: UInt64
    var l7: UInt64
    var l8: UInt64
    var l9: UInt64

    static var zero: FieldElement { FieldElement(l0: 0, l1: 0, l2: 0, l3: 0, l4: 0, l5: 0, l6: 0, l7: 0, l8: 0, l9: 0) }
    static var one: FieldElement { FieldElement(l0: 1, l1: 0, l2: 0, l3: 0, l4: 0, l5: 0, l6: 0, l7: 0, l8: 0, l9: 0) }

    /// The Edwards curve constant d = -121665/121666.
    static var edwardsD: FieldElement { FieldElement(l0: 0x35978a3, l1: 0xd37284, l2: 0x3156ebd, l3: 0x6a0a0e, l4: 0x1c029, l5: 0x179e898, l6: 0x3a03cbb, l7: 0x1ce7198, l8: 0x2e2b6ff, l9: 0x1480db3) }
    /// 2d, used by point addition.
    static var edwardsD2: FieldElement { FieldElement(l0: 0x2b2f159, l1: 0x1a6e509, l2: 0x22add7a, l3: 0xd4141d, l4: 0x38052, l5: 0xf3d130, l6: 0x3407977, l7: 0x19ce331, l8: 0x1c56dff, l9: 0x901b67) }
    /// A square root of -1: 2^((p-1)/4).
    static var sqrtMinusOne: FieldElement { FieldElement(l0: 0x20ea0b0, l1: 0x186c9d2, l2: 0x8f189d, l3: 0x35697f, l4: 0xbd0c60, l5: 0x1fbd7a7, l6: 0x2804c9e, l7: 0x1e16569, l8: 0x4fc1d, l9: 0xae0c92) }
    /// The Ed25519 base point: y = 4/5 and the even x.
    static var basePointX: FieldElement { FieldElement(l0: 0x325d51a, l1: 0x18b5823, l2: 0xf6592a, l3: 0x104a92d, l4: 0x1a4b31d, l5: 0x1d6dc5c, l6: 0x27118fe, l7: 0x7fd814, l8: 0x13cd6e5, l9: 0x85a4db) }
    static var basePointY: FieldElement { FieldElement(l0: 0x2666658, l1: 0x1999999, l2: 0xcccccc, l3: 0x1333333, l4: 0x1999999, l5: 0x666666, l6: 0x3333333, l7: 0xcccccc, l8: 0x2666666, l9: 0x1999999) }
    /// (A - 2) / 4 = 121665 for the Montgomery curve y² = x³ + 486662x² + x.
    static var montgomeryA24: FieldElement { FieldElement(l0: 0x1db41, l1: 0x0, l2: 0x0, l3: 0x0, l4: 0x0, l5: 0x0, l6: 0x0, l7: 0x0, l8: 0x0, l9: 0x0) }

    /// Loads 32 little-endian bytes, ignoring the top bit (bit 255). A
    /// value of p or more is accepted and treated as its residue.
    init(bytes bytes: &Slice[UInt8]) {
        var padded = Array[UInt8](repeating: 0, count: 40);
        for i in 0..<32 { padded(i) = bytes(i); }
        self.l0 = loadBits(padded, 0) & mask26;
        self.l1 = loadBits(padded, 26) & mask25;
        self.l2 = loadBits(padded, 51) & mask26;
        self.l3 = loadBits(padded, 77) & mask25;
        self.l4 = loadBits(padded, 102) & mask26;
        self.l5 = loadBits(padded, 128) & mask25;
        self.l6 = loadBits(padded, 153) & mask26;
        self.l7 = loadBits(padded, 179) & mask25;
        self.l8 = loadBits(padded, 204) & mask26;
        self.l9 = loadBits(padded, 230) & mask25;
    }

    init(l0 l0: UInt64, l1 l1: UInt64, l2 l2: UInt64, l3 l3: UInt64, l4 l4: UInt64,
         l5 l5: UInt64, l6 l6: UInt64, l7 l7: UInt64, l8 l8: UInt64, l9 l9: UInt64) {
        self.l0 = l0; self.l1 = l1; self.l2 = l2; self.l3 = l3; self.l4 = l4;
        self.l5 = l5; self.l6 = l6; self.l7 = l7; self.l8 = l8; self.l9 = l9;
    }

    /// Propagates carries so every limb is back within (a hair over) its
    /// width, folding the carry out of the top limb in as 19 (2^255 ≡ 19).
    /// Each input may be as large as 2^61.
    static func carried(
        z0: UInt64, z1: UInt64, z2: UInt64, z3: UInt64, z4: UInt64,
        z5: UInt64, z6: UInt64, z7: UInt64, z8: UInt64, z9: UInt64
    ) -> FieldElement {
        let c1 = z1 + (z0 >> 26);
        let c2 = z2 + (c1 >> 25);
        let c3 = z3 + (c2 >> 26);
        let c4 = z4 + (c3 >> 25);
        let c5 = z5 + (c4 >> 26);
        let c6 = z6 + (c5 >> 25);
        let c7 = z7 + (c6 >> 26);
        let c8 = z8 + (c7 >> 25);
        let c9 = z9 + (c8 >> 26);
        let c0 = (z0 & mask26) + 19 * (c9 >> 25);
        FieldElement(
            l0: c0 & mask26, l1: (c1 & mask25) + (c0 >> 26), l2: c2 & mask26, l3: c3 & mask25, l4: c4 & mask26,
            l5: c5 & mask25, l6: c6 & mask26, l7: c7 & mask25, l8: c8 & mask26, l9: c9 & mask25
        )
    }

    func added(to o: FieldElement) -> FieldElement {
        FieldElement.carried(
            self.l0 + o.l0, self.l1 + o.l1, self.l2 + o.l2, self.l3 + o.l3, self.l4 + o.l4,
            self.l5 + o.l5, self.l6 + o.l6, self.l7 + o.l7, self.l8 + o.l8, self.l9 + o.l9
        )
    }

    /// `self - o`. Adds 16p first so no limb goes negative.
    func subtracting(o: FieldElement) -> FieldElement {
        FieldElement.carried(
            (self.l0 + 0x3ffffed0) - o.l0, (self.l1 + 0x1ffffff0) - o.l1,
            (self.l2 + 0x3ffffff0) - o.l2, (self.l3 + 0x1ffffff0) - o.l3,
            (self.l4 + 0x3ffffff0) - o.l4, (self.l5 + 0x1ffffff0) - o.l5,
            (self.l6 + 0x3ffffff0) - o.l6, (self.l7 + 0x1ffffff0) - o.l7,
            (self.l8 + 0x3ffffff0) - o.l8, (self.l9 + 0x1ffffff0) - o.l9
        )
    }

    func negated() -> FieldElement { FieldElement.zero.subtracting(self) }

    /// `self * o`. Schoolbook multiplication with the wrap-around terms
    /// scaled by 19, and odd-times-odd terms doubled because two odd
    /// limbs' weights multiply to one bit more than their slot.
    func multiplied(by o: FieldElement) -> FieldElement {
        let a0 = self.l0; let a1 = self.l1; let a2 = self.l2; let a3 = self.l3; let a4 = self.l4;
        let a5 = self.l5; let a6 = self.l6; let a7 = self.l7; let a8 = self.l8; let a9 = self.l9;
        let b0 = o.l0; let b1 = o.l1; let b2 = o.l2; let b3 = o.l3; let b4 = o.l4;
        let b5 = o.l5; let b6 = o.l6; let b7 = o.l7; let b8 = o.l8; let b9 = o.l9;
        let a1_2 = a1 * 2; let a3_2 = a3 * 2; let a5_2 = a5 * 2; let a7_2 = a7 * 2; let a9_2 = a9 * 2;
        let b1_19 = b1 * 19; let b2_19 = b2 * 19; let b3_19 = b3 * 19; let b4_19 = b4 * 19; let b5_19 = b5 * 19;
        let b6_19 = b6 * 19; let b7_19 = b7 * 19; let b8_19 = b8 * 19; let b9_19 = b9 * 19;
        let z0 = a0 * b0 + a1_2 * b9_19 + a2 * b8_19 + a3_2 * b7_19 + a4 * b6_19
            + a5_2 * b5_19 + a6 * b4_19 + a7_2 * b3_19 + a8 * b2_19 + a9_2 * b1_19;
        let z1 = a0 * b1 + a1 * b0 + a2 * b9_19 + a3 * b8_19 + a4 * b7_19
            + a5 * b6_19 + a6 * b5_19 + a7 * b4_19 + a8 * b3_19 + a9 * b2_19;
        let z2 = a0 * b2 + a1_2 * b1 + a2 * b0 + a3_2 * b9_19 + a4 * b8_19
            + a5_2 * b7_19 + a6 * b6_19 + a7_2 * b5_19 + a8 * b4_19 + a9_2 * b3_19;
        let z3 = a0 * b3 + a1 * b2 + a2 * b1 + a3 * b0 + a4 * b9_19
            + a5 * b8_19 + a6 * b7_19 + a7 * b6_19 + a8 * b5_19 + a9 * b4_19;
        let z4 = a0 * b4 + a1_2 * b3 + a2 * b2 + a3_2 * b1 + a4 * b0
            + a5_2 * b9_19 + a6 * b8_19 + a7_2 * b7_19 + a8 * b6_19 + a9_2 * b5_19;
        let z5 = a0 * b5 + a1 * b4 + a2 * b3 + a3 * b2 + a4 * b1
            + a5 * b0 + a6 * b9_19 + a7 * b8_19 + a8 * b7_19 + a9 * b6_19;
        let z6 = a0 * b6 + a1_2 * b5 + a2 * b4 + a3_2 * b3 + a4 * b2
            + a5_2 * b1 + a6 * b0 + a7_2 * b9_19 + a8 * b8_19 + a9_2 * b7_19;
        let z7 = a0 * b7 + a1 * b6 + a2 * b5 + a3 * b4 + a4 * b3
            + a5 * b2 + a6 * b1 + a7 * b0 + a8 * b9_19 + a9 * b8_19;
        let z8 = a0 * b8 + a1_2 * b7 + a2 * b6 + a3_2 * b5 + a4 * b4
            + a5_2 * b3 + a6 * b2 + a7_2 * b1 + a8 * b0 + a9_2 * b9_19;
        let z9 = a0 * b9 + a1 * b8 + a2 * b7 + a3 * b6 + a4 * b5
            + a5 * b4 + a6 * b3 + a7 * b2 + a8 * b1 + a9 * b0;
        FieldElement.carried(z0, z1, z2, z3, z4, z5, z6, z7, z8, z9)
    }

    func squared() -> FieldElement { self.multiplied(by: self) }

    /// `self^(2^count)`: `count` squarings.
    func squared(times count: Int64) -> FieldElement {
        var r = self;
        for _ in 0..<count { r = r.squared(); }
        r
    }

    /// `(self^(2^250 - 1), self^11)`, the shared start of the inversion
    /// and square-root exponent chains.
    func powerChain() -> (FieldElement, FieldElement) {
        let z2 = self.squared();
        let z9 = z2.squared(times: 2).multiplied(by: self);
        let z11 = z9.multiplied(by: z2);
        let z2_5 = z11.squared().multiplied(by: z9);                 // 2^5 - 1
        let z2_10 = z2_5.squared(times: 5).multiplied(by: z2_5);     // 2^10 - 1
        let z2_20 = z2_10.squared(times: 10).multiplied(by: z2_10);  // 2^20 - 1
        let z2_40 = z2_20.squared(times: 20).multiplied(by: z2_20);  // 2^40 - 1
        let z2_50 = z2_40.squared(times: 10).multiplied(by: z2_10);  // 2^50 - 1
        let z2_100 = z2_50.squared(times: 50).multiplied(by: z2_50); // 2^100 - 1
        let z2_200 = z2_100.squared(times: 100).multiplied(by: z2_100);
        let z2_250 = z2_200.squared(times: 50).multiplied(by: z2_50);
        (z2_250, z11)
    }

    /// The multiplicative inverse, `self^(p - 2)`; zero maps to zero.
    func inverted() -> FieldElement {
        let (z2_250, z11) = self.powerChain();
        z2_250.squared(times: 5).multiplied(by: z11)                 // 2^255 - 21
    }

    /// `self^((p - 5) / 8)` = `self^(2^252 - 3)`, the core of the square
    /// root used to decompress points.
    func powP58() -> FieldElement {
        let (z2_250, _) = self.powerChain();
        z2_250.squared(times: 2).multiplied(by: self)
    }

    /// The canonical 32-byte little-endian encoding, fully reduced mod p.
    func toBytes() -> Array[UInt8] {
        // q = 1 exactly when the value is p or more: the carry out of
        // (value + 19) at bit 255.
        var q = (self.l0 + 19) >> 26;
        q = (self.l1 + q) >> 25; q = (self.l2 + q) >> 26; q = (self.l3 + q) >> 25;
        q = (self.l4 + q) >> 26; q = (self.l5 + q) >> 25; q = (self.l6 + q) >> 26;
        q = (self.l7 + q) >> 25; q = (self.l8 + q) >> 26; q = (self.l9 + q) >> 25;
        // Subtract q·p by adding 19q and dropping bit 255.
        var limbs: [UInt64] = [self.l0 + 19 * q, self.l1, self.l2, self.l3, self.l4, self.l5, self.l6, self.l7, self.l8, self.l9];
        for i in 0..<9 {
            let width: Int64 = if i % 2 == 0 { 26 } else { 25 };
            limbs(i + 1) = limbs(i + 1) + (limbs(i) >> width);
            limbs(i) = limbs(i) & if i % 2 == 0 { mask26 } else { mask25 };
        }
        limbs(9) = limbs(9) & mask25;

        var out: [UInt8] = [];
        var accumulator: UInt64 = 0;
        var bits: Int64 = 0;
        for i in 0..<10 {
            accumulator = accumulator | (limbs(i) << bits);
            bits += if i % 2 == 0 { 26 } else { 25 };
            while bits >= 8 {
                out.append(UInt8(truncating: accumulator & 0xff));
                accumulator = accumulator >> 8;
                bits -= 8;
            }
        }
        out.append(UInt8(truncating: accumulator & 0xff));
        out
    }

    /// Whether the value is zero mod p. Constant-time.
    var isZero: Bool {
        var acc: UInt8 = 0;
        for b in self.toBytes() { acc = acc | b; }
        acc == 0
    }

    /// The low bit of the canonical encoding: the "sign" of an x
    /// coordinate in point compression.
    var isNegative: Bool { self.toBytes()(0) & 1 == 1 }

    /// Constant-time equality of the values mod p.
    func isEqual(to o: FieldElement) -> Bool { self.subtracting(o).isZero }

    /// `other` when `choice` is 1, `self` when it is 0, without branching.
    func selected(other: FieldElement, when choice: UInt64) -> FieldElement {
        let m = bitMask(choice);
        FieldElement(
            l0: self.l0 ^ (m & (self.l0 ^ other.l0)), l1: self.l1 ^ (m & (self.l1 ^ other.l1)),
            l2: self.l2 ^ (m & (self.l2 ^ other.l2)), l3: self.l3 ^ (m & (self.l3 ^ other.l3)),
            l4: self.l4 ^ (m & (self.l4 ^ other.l4)), l5: self.l5 ^ (m & (self.l5 ^ other.l5)),
            l6: self.l6 ^ (m & (self.l6 ^ other.l6)), l7: self.l7 ^ (m & (self.l7 ^ other.l7)),
            l8: self.l8 ^ (m & (self.l8 ^ other.l8)), l9: self.l9 ^ (m & (self.l9 ^ other.l9))
        )
    }
}

/// The 64 bits of `padded` starting at bit `offset`, little-endian.
/// `padded` has 8 spare bytes so the read never runs off the end.
func loadBits(padded: Array[UInt8], offset: Int64) -> UInt64 {
    let start = offset / 8;
    var word: UInt64 = 0;
    for i in 0..<8 {
        word = word | (UInt64(from: padded(start + i)) << (8 * i));
    }
    word >> (offset % 8)
}
