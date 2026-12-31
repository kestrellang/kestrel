module crypto.curve25519

// The twisted Edwards curve -x² + y² = 1 + d x² y² of Ed25519, and the
// Montgomery ladder of X25519.
//
// Points are in extended coordinates (X : Y : Z : T) with x = X/Z,
// y = Y/Z, T = XY/Z. The addition formula is complete for this curve: it
// is correct for every pair of inputs, including doubling and the
// identity, so scalar multiplication needs no special cases and no
// data-dependent branches.

/// A point on the Ed25519 curve. Internal to the package.
struct EdwardsPoint {
    var x: FieldElement
    var y: FieldElement
    var z: FieldElement
    var t: FieldElement

    /// The neutral element (0, 1).
    static var identity: EdwardsPoint {
        EdwardsPoint(x: FieldElement.zero, y: FieldElement.one, z: FieldElement.one, t: FieldElement.zero)
    }

    /// The standard base point B.
    static var basePoint: EdwardsPoint {
        let x = FieldElement.basePointX;
        let y = FieldElement.basePointY;
        EdwardsPoint(x: x, y: y, z: FieldElement.one, t: x.multiplied(by: y))
    }

    /// Decodes a compressed point (RFC 8032 §5.1.3): the y coordinate
    /// with the sign of x in the top bit. Returns null if the bytes are
    /// not 32 long, y is not below p, or no such point is on the curve.
    /// Works on public data, so it may branch.
    static func decoding(bytes: &Slice[UInt8]) -> EdwardsPoint? {
        if bytes.count != 32 { return null; }
        let sign = bytes(31) >> 7;
        let y = FieldElement(bytes: bytes);
        // Reject a non-canonical y (p or more): re-encoding must give the
        // input back, apart from the sign bit.
        let canonical = y.toBytes();
        for i in 0..<31 {
            if canonical(i) != bytes(i) { return null; }
        }
        if canonical(31) != bytes(31) & 0x7f { return null; }

        // x² = (y² - 1) / (d y² + 1) = u / v, solved as
        // x = u v³ (u v⁷)^((p-5)/8), which avoids a separate inversion.
        let ySquared = y.squared();
        let u = ySquared.subtracting(FieldElement.one);
        let v = ySquared.multiplied(by: FieldElement.edwardsD).added(to: FieldElement.one);
        let v3 = v.squared().multiplied(by: v);
        let v7 = v3.squared().multiplied(by: v);
        var x = u.multiplied(by: v3).multiplied(by: u.multiplied(by: v7).powP58());
        let check = v.multiplied(by: x.squared());
        if not check.isEqual(to: u) {
            // The other candidate is x·sqrt(-1); if that fails too, u/v
            // is not a square and the bytes are not a point.
            if not check.isEqual(to: u.negated()) { return null; }
            x = x.multiplied(by: FieldElement.sqrtMinusOne);
        }
        // x = 0 has no negative form.
        if x.isZero and sign == 1 { return null; }
        if x.isNegative != (sign == 1) { x = x.negated(); }
        EdwardsPoint(x: x, y: y, z: FieldElement.one, t: x.multiplied(by: y))
    }

    /// The 32-byte compressed encoding.
    func encoded() -> Array[UInt8] {
        let zInverse = self.z.inverted();
        let affineX = self.x.multiplied(by: zInverse);
        var out = self.y.multiplied(by: zInverse).toBytes();
        if affineX.isNegative { out(31) = out(31) | 0x80; }
        out
    }

    /// `self + o` (add-2008-hwcd-3, complete for a = -1).
    func added(to o: EdwardsPoint) -> EdwardsPoint {
        let a = self.y.subtracting(self.x).multiplied(by: o.y.subtracting(o.x));
        let b = self.y.added(to: self.x).multiplied(by: o.y.added(to: o.x));
        let c = self.t.multiplied(by: FieldElement.edwardsD2).multiplied(by: o.t);
        let zz = self.z.multiplied(by: o.z);
        let d = zz.added(to: zz);
        let e = b.subtracting(a);
        let f = d.subtracting(c);
        let g = d.added(to: c);
        let h = b.added(to: a);
        EdwardsPoint(x: e.multiplied(by: f), y: g.multiplied(by: h), z: f.multiplied(by: g), t: e.multiplied(by: h))
    }

    /// `2 · self` (dbl-2008-hwcd), cheaper than `added(to: self)`.
    func doubled() -> EdwardsPoint {
        let a = self.x.squared();
        let b = self.y.squared();
        let zz = self.z.squared();
        let c = zz.added(to: zz);
        let d = a.negated();
        let xy = self.x.added(to: self.y);
        let e = xy.squared().subtracting(a).subtracting(b);
        let g = d.added(to: b);
        let f = g.subtracting(c);
        let h = d.subtracting(b);
        EdwardsPoint(x: e.multiplied(by: f), y: g.multiplied(by: h), z: f.multiplied(by: g), t: e.multiplied(by: h))
    }

    /// `-self`.
    func negated() -> EdwardsPoint {
        EdwardsPoint(x: self.x.negated(), y: self.y, z: self.z, t: self.t.negated())
    }

    /// `other` when `choice` is 1, `self` when it is 0, without branching.
    func selected(other: EdwardsPoint, when choice: UInt64) -> EdwardsPoint {
        EdwardsPoint(
            x: self.x.selected(other.x, when: choice), y: self.y.selected(other.y, when: choice),
            z: self.z.selected(other.z, when: choice), t: self.t.selected(other.t, when: choice)
        )
    }

    /// `scalar · self` for a 32-byte little-endian scalar. Double-and-add
    /// that always computes the addition and keeps it by mask, so the
    /// sequence of operations is the same for every scalar.
    func multiplied(by scalar: &Slice[UInt8]) -> EdwardsPoint {
        var result = EdwardsPoint.identity;
        var bit: Int64 = 255;
        while bit >= 0 {
            result = result.doubled();
            let choice = UInt64(from: (scalar(bit / 8) >> (bit % 8)) & 1);
            result = result.selected(result.added(to: self), when: choice);
            bit -= 1;
        }
        result
    }
}

/// X25519 (RFC 7748 §5): the u coordinate of `scalar · point` on the
/// Montgomery curve, by the Montgomery ladder with constant-time swaps.
/// `scalar` is clamped here; bit 255 of `u` is ignored as the RFC requires.
func montgomeryLadder(scalar: &Slice[UInt8], u: &Slice[UInt8]) -> Array[UInt8] {
    var k: [UInt8] = [];
    k.append(contentsOf: scalar);
    k(0) = k(0) & 248;
    k(31) = (k(31) & 127) | 64;

    let x1 = FieldElement(bytes: u);
    var x2 = FieldElement.one;
    var z2 = FieldElement.zero;
    var x3 = x1;
    var z3 = FieldElement.one;
    var swap: UInt64 = 0;

    var bit: Int64 = 254;
    while bit >= 0 {
        let kBit = UInt64(from: (k(bit / 8) >> (bit % 8)) & 1);
        swap = swap ^ kBit;
        let swappedX2 = x2.selected(x3, when: swap);
        x3 = x3.selected(x2, when: swap);
        x2 = swappedX2;
        let swappedZ2 = z2.selected(z3, when: swap);
        z3 = z3.selected(z2, when: swap);
        z2 = swappedZ2;
        swap = kBit;

        let a = x2.added(to: z2);
        let aa = a.squared();
        let b = x2.subtracting(z2);
        let bb = b.squared();
        let e = aa.subtracting(bb);
        let c = x3.added(to: z3);
        let d = x3.subtracting(z3);
        let da = d.multiplied(by: a);
        let cb = c.multiplied(by: b);
        x3 = da.added(to: cb).squared();
        z3 = x1.multiplied(by: da.subtracting(cb).squared());
        x2 = aa.multiplied(by: bb);
        z2 = e.multiplied(by: aa.added(to: FieldElement.montgomeryA24.multiplied(by: e)));
        bit -= 1;
    }
    let finalX2 = x2.selected(x3, when: swap);
    let finalZ2 = z2.selected(z3, when: swap);
    finalX2.multiplied(by: finalZ2.inverted()).toBytes()
}
