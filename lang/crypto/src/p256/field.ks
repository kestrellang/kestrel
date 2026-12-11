module crypto.p256

import crypto.bytes.(bitMask)
import crypto.modular.(addCarry, subtractBorrow, multiplyAdd)

// Arithmetic in GF(p) for the NIST P-256 prime
// p = 2^256 - 2^224 + 2^192 + 2^96 - 1.
//
// This is the same Montgomery arithmetic as `crypto.modular.Modulus`,
// specialized to four limbs held in a struct: curve operations do
// thousands of field multiplications, and keeping an element out of the
// heap makes each one several times cheaper. An element is always in
// Montgomery form (x·2^256 mod p) and always below p. For this prime
// -p⁻¹ mod 2^64 is 1, so the reduction multiplier m is just the low limb.
//
// Constant-time: straight-line code, carries by bit arithmetic, selection
// by mask.

let p0: UInt64 = 0xffffffffffffffff
let p1: UInt64 = 0x00000000ffffffff
let p2: UInt64 = 0x0000000000000000
let p3: UInt64 = 0xffffffff00000001

/// An element of GF(p) for P-256, in Montgomery form. Internal to the
/// package.
struct P256FieldElement {
    var l0: UInt64
    var l1: UInt64
    var l2: UInt64
    var l3: UInt64

    static var zero: P256FieldElement { P256FieldElement(l0: 0, l1: 0, l2: 0, l3: 0) }
    /// 1, which in Montgomery form is 2^256 mod p.
    static var one: P256FieldElement { P256FieldElement(l0: 0x0000000000000001, l1: 0xffffffff00000000, l2: 0xffffffffffffffff, l3: 0x00000000fffffffe) }
    /// 2^512 mod p: multiplying by it converts into Montgomery form.
    static var rSquared: P256FieldElement { P256FieldElement(l0: 0x0000000000000003, l1: 0xfffffffbffffffff, l2: 0xfffffffffffffffe, l3: 0x00000004fffffffd) }
    /// The curve constant b of y² = x³ - 3x + b.
    static var curveB: P256FieldElement { P256FieldElement(l0: 0xd89cdf6229c4bddf, l1: 0xacf005cd78843090, l2: 0xe5a220abf7212ed6, l3: 0xdc30061d04874834) }
    /// The base point's coordinates.
    static var generatorX: P256FieldElement { P256FieldElement(l0: 0x79e730d418a9143c, l1: 0x75ba95fc5fedb601, l2: 0x79fb732b77622510, l3: 0x18905f76a53755c6) }
    static var generatorY: P256FieldElement { P256FieldElement(l0: 0xddf25357ce95560a, l1: 0x8b4ab8e4ba19e45c, l2: 0xd2e88688dd21f325, l3: 0x8571ff1825885d85) }

    /// Loads a 32-byte big-endian value, reducing it mod p. Use
    /// `decoding` where a value of p or more must be rejected.
    init(bytes bytes: &Slice[UInt8]) {
        var limbs = Array[UInt64](repeating: 0, count: 4);
        for i in 0..<32 {
            let position = 31 - i;
            limbs(position / 8) = limbs(position / 8) | (UInt64(from: bytes(i)) << (8 * (position % 8)));
        }
        // Montgomery multiplication accepts any first operand below
        // 2^256 and returns a reduced result.
        let encoded = P256FieldElement(l0: limbs(0), l1: limbs(1), l2: limbs(2), l3: limbs(3)).multiplied(by: P256FieldElement.rSquared);
        self.l0 = encoded.l0; self.l1 = encoded.l1; self.l2 = encoded.l2; self.l3 = encoded.l3;
    }

    init(l0 l0: UInt64, l1 l1: UInt64, l2 l2: UInt64, l3 l3: UInt64) {
        self.l0 = l0; self.l1 = l1; self.l2 = l2; self.l3 = l3;
    }

    /// Loads a 32-byte big-endian coordinate, or null if it is not
    /// below p. For public values only: it may branch.
    static func decoding(bytes: &Slice[UInt8]) -> P256FieldElement? {
        if bytes.count != 32 { return null; }
        let element = P256FieldElement(bytes: bytes);
        // A canonical value survives the round trip unchanged.
        let canonical = element.toBytes();
        for i in 0..<32 {
            if canonical(i) != bytes(i) { return null; }
        }
        element
    }

    /// The value as 32 big-endian bytes, out of Montgomery form.
    func toBytes() -> Array[UInt8] {
        let plain = self.multiplied(by: P256FieldElement(l0: 1, l1: 0, l2: 0, l3: 0));
        var out: [UInt8] = plain.l3.toBytesBigEndian();
        out.append(contentsOf: plain.l2.toBytesBigEndian());
        out.append(contentsOf: plain.l1.toBytesBigEndian());
        out.append(contentsOf: plain.l0.toBytesBigEndian());
        out
    }

    func added(to o: P256FieldElement) -> P256FieldElement {
        let (s0, carry0) = addCarry(self.l0, o.l0, 0);
        let (s1, carry1) = addCarry(self.l1, o.l1, carry0);
        let (s2, carry2) = addCarry(self.l2, o.l2, carry1);
        let (s3, carry3) = addCarry(self.l3, o.l3, carry2);
        let (d0, borrow0) = subtractBorrow(s0, p0, 0);
        let (d1, borrow1) = subtractBorrow(s1, p1, borrow0);
        let (d2, borrow2) = subtractBorrow(s2, p2, borrow1);
        let (d3, borrow3) = subtractBorrow(s3, p3, borrow2);
        // Keep the difference unless it went negative with no overflow bit to cover it.
        let mask = bitMask(carry3 | (1 ^ borrow3));
        P256FieldElement(
            l0: s0 ^ (mask & (s0 ^ d0)), l1: s1 ^ (mask & (s1 ^ d1)),
            l2: s2 ^ (mask & (s2 ^ d2)), l3: s3 ^ (mask & (s3 ^ d3))
        )
    }

    /// `self - o`: subtracts, then adds p back if that borrowed.
    func subtracting(o: P256FieldElement) -> P256FieldElement {
        let (d0, borrow0) = subtractBorrow(self.l0, o.l0, 0);
        let (d1, borrow1) = subtractBorrow(self.l1, o.l1, borrow0);
        let (d2, borrow2) = subtractBorrow(self.l2, o.l2, borrow1);
        let (d3, borrow3) = subtractBorrow(self.l3, o.l3, borrow2);
        let mask = bitMask(borrow3);
        let (r0, carry0) = addCarry(d0, p0 & mask, 0);
        let (r1, carry1) = addCarry(d1, p1 & mask, carry0);
        let (r2, carry2) = addCarry(d2, p2 & mask, carry1);
        let (r3, _) = addCarry(d3, p3 & mask, carry2);
        P256FieldElement(l0: r0, l1: r1, l2: r2, l3: r3)
    }

    /// Montgomery multiplication, `self · o · 2^-256 mod p`: four rounds
    /// of the CIOS loop in `Modulus.multiplied`, unrolled.
    func multiplied(by o: P256FieldElement) -> P256FieldElement {
        let a0 = self.l0; let a1 = self.l1; let a2 = self.l2; let a3 = self.l3;
        let b0 = o.l0; let b1 = o.l1; let b2 = o.l2; let b3 = o.l3;
        // Round 0: add a·b0, then add m·p and drop the low limb.
        let (u00, c00) = multiplyAdd(0, a0, b0, 0);
        let (u01, c01) = multiplyAdd(0, a1, b0, c00);
        let (u02, c02) = multiplyAdd(0, a2, b0, c01);
        let (u03, c03) = multiplyAdd(0, a3, b0, c02);
        let (upper0, over0) = addCarry(0, c03, 0);
        let m0 = u00;
        let (_, k00) = multiplyAdd(u00, m0, p0, 0);
        let (v00, k01) = multiplyAdd(u01, m0, p1, k00);
        let (v01, k02) = multiplyAdd(u02, m0, p2, k01);
        let (v02, k03) = multiplyAdd(u03, m0, p3, k02);
        let (v03, carry0) = addCarry(upper0, k03, 0);
        let top0 = over0.addWrapping(carry0);
        // Round 1: add a·b1, then add m·p and drop the low limb.
        let (u10, c10) = multiplyAdd(v00, a0, b1, 0);
        let (u11, c11) = multiplyAdd(v01, a1, b1, c10);
        let (u12, c12) = multiplyAdd(v02, a2, b1, c11);
        let (u13, c13) = multiplyAdd(v03, a3, b1, c12);
        let (upper1, over1) = addCarry(top0, c13, 0);
        let m1 = u10;
        let (_, k10) = multiplyAdd(u10, m1, p0, 0);
        let (v10, k11) = multiplyAdd(u11, m1, p1, k10);
        let (v11, k12) = multiplyAdd(u12, m1, p2, k11);
        let (v12, k13) = multiplyAdd(u13, m1, p3, k12);
        let (v13, carry1) = addCarry(upper1, k13, 0);
        let top1 = over1.addWrapping(carry1);
        // Round 2: add a·b2, then add m·p and drop the low limb.
        let (u20, c20) = multiplyAdd(v10, a0, b2, 0);
        let (u21, c21) = multiplyAdd(v11, a1, b2, c20);
        let (u22, c22) = multiplyAdd(v12, a2, b2, c21);
        let (u23, c23) = multiplyAdd(v13, a3, b2, c22);
        let (upper2, over2) = addCarry(top1, c23, 0);
        let m2 = u20;
        let (_, k20) = multiplyAdd(u20, m2, p0, 0);
        let (v20, k21) = multiplyAdd(u21, m2, p1, k20);
        let (v21, k22) = multiplyAdd(u22, m2, p2, k21);
        let (v22, k23) = multiplyAdd(u23, m2, p3, k22);
        let (v23, carry2) = addCarry(upper2, k23, 0);
        let top2 = over2.addWrapping(carry2);
        // Round 3: add a·b3, then add m·p and drop the low limb.
        let (u30, c30) = multiplyAdd(v20, a0, b3, 0);
        let (u31, c31) = multiplyAdd(v21, a1, b3, c30);
        let (u32, c32) = multiplyAdd(v22, a2, b3, c31);
        let (u33, c33) = multiplyAdd(v23, a3, b3, c32);
        let (upper3, over3) = addCarry(top2, c33, 0);
        let m3 = u30;
        let (_, k30) = multiplyAdd(u30, m3, p0, 0);
        let (v30, k31) = multiplyAdd(u31, m3, p1, k30);
        let (v31, k32) = multiplyAdd(u32, m3, p2, k31);
        let (v32, k33) = multiplyAdd(u33, m3, p3, k32);
        let (v33, carry3) = addCarry(upper3, k33, 0);
        let top3 = over3.addWrapping(carry3);
        let (d0, borrow0) = subtractBorrow(v30, p0, 0);
        let (d1, borrow1) = subtractBorrow(v31, p1, borrow0);
        let (d2, borrow2) = subtractBorrow(v32, p2, borrow1);
        let (d3, borrow3) = subtractBorrow(v33, p3, borrow2);
        // Keep the difference unless it went negative with no overflow bit to cover it.
        let mask = bitMask(top3 | (1 ^ borrow3));
        P256FieldElement(
            l0: v30 ^ (mask & (v30 ^ d0)), l1: v31 ^ (mask & (v31 ^ d1)),
            l2: v32 ^ (mask & (v32 ^ d2)), l3: v33 ^ (mask & (v33 ^ d3))
        )
    }

    func squared() -> P256FieldElement { self.multiplied(by: self) }

    /// The inverse, `self^(p - 2)`; zero maps to zero. The exponent is
    /// a public constant, so branching on its bits leaks nothing.
    func inverted() -> P256FieldElement {
        // p - 2, most significant limb first.
        let exponent: [UInt64] = [0xffffffff00000001, 0x0000000000000000, 0x00000000ffffffff, 0xfffffffffffffffd];
        var result = P256FieldElement.one;
        for limb in exponent {
            var bit: Int64 = 63;
            while bit >= 0 {
                result = result.squared();
                if (limb >> bit) & 1 == 1 { result = result.multiplied(by: self); }
                bit -= 1;
            }
        }
        result
    }

    /// 1 if the value is zero, else 0. Constant-time.
    var isZero: UInt64 {
        let acc = self.l0 | self.l1 | self.l2 | self.l3;
        1 ^ ((acc | UInt64.zero.subtractWrapping(acc)) >> 63)
    }

    /// 1 if the values are equal, else 0. Constant-time.
    func isEqual(to o: P256FieldElement) -> UInt64 {
        let acc = (self.l0 ^ o.l0) | (self.l1 ^ o.l1) | (self.l2 ^ o.l2) | (self.l3 ^ o.l3);
        1 ^ ((acc | UInt64.zero.subtractWrapping(acc)) >> 63)
    }

    /// `other` when `choice` is 1, `self` when it is 0, without branching.
    func selected(other: P256FieldElement, when choice: UInt64) -> P256FieldElement {
        let m = bitMask(choice);
        P256FieldElement(
            l0: self.l0 ^ (m & (self.l0 ^ other.l0)), l1: self.l1 ^ (m & (self.l1 ^ other.l1)),
            l2: self.l2 ^ (m & (self.l2 ^ other.l2)), l3: self.l3 ^ (m & (self.l3 ^ other.l3))
        )
    }
}
