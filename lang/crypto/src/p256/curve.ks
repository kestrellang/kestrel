module crypto.p256

// The NIST P-256 curve y² = x³ - 3x + b (FIPS 186-4 §D.1.2.3), in
// constant time.
//
// Points are in homogeneous projective coordinates (X : Y : Z) with
// x = X/Z, y = Y/Z and Z = 0 for the point at infinity. Addition and
// doubling use the complete formulas of Renes, Costello and Batina
// ("Complete addition formulas for prime order elliptic curves",
// Eurocrypt 2016, Algorithms 4 and 6): one straight-line formula is
// correct for every input, including equal points, opposite points and
// infinity. The textbook formulas need a branch for each of those
// cases, and a branch on a secret-dependent point is a side channel.

/// A point on P-256. Internal to the package.
struct P256Point {
    var x: P256FieldElement
    var y: P256FieldElement
    var z: P256FieldElement

    /// The point at infinity (0 : 1 : 0).
    static var infinity: P256Point {
        P256Point(x: P256FieldElement.zero, y: P256FieldElement.one, z: P256FieldElement.zero)
    }

    /// The standard base point G.
    static var generator: P256Point {
        P256Point(x: P256FieldElement.generatorX, y: P256FieldElement.generatorY, z: P256FieldElement.one)
    }

    /// The point with the given affine coordinates (32 big-endian bytes
    /// each), or null if a coordinate is not below p or the point is not
    /// on the curve. For public values: it may branch.
    static func decoding(x xBytes: &Slice[UInt8], y yBytes: &Slice[UInt8]) -> P256Point? {
        guard let some x = P256FieldElement.decoding(xBytes) else { return null; }
        guard let some y = P256FieldElement.decoding(yBytes) else { return null; }
        // y² = x³ - 3x + b
        let three = x.added(to: x).added(to: x);
        let right = x.squared().multiplied(by: x).subtracting(three).added(to: P256FieldElement.curveB);
        if y.squared().isEqual(to: right) != 1 { return null; }
        P256Point(x: x, y: y, z: P256FieldElement.one)
    }

    /// 1 if this is the point at infinity, else 0. Constant-time.
    var isInfinity: UInt64 { self.z.isZero }

    /// The affine coordinates as 32 big-endian bytes each. For the
    /// point at infinity both are zero; check `isInfinity`.
    func affine() -> (Array[UInt8], Array[UInt8]) {
        let zInverse = self.z.inverted();
        (self.x.multiplied(by: zInverse).toBytes(), self.y.multiplied(by: zInverse).toBytes())
    }

    /// `self + o` (Renes–Costello–Batina Algorithm 4, for a = -3).
    func added(to o: P256Point) -> P256Point {
        let b = P256FieldElement.curveB;
        var t0 = self.x.multiplied(by: o.x);
        var t1 = self.y.multiplied(by: o.y);
        var t2 = self.z.multiplied(by: o.z);
        var t3 = self.x.added(to: self.y).multiplied(by: o.x.added(to: o.y));
        var t4 = t0.added(to: t1);
        t3 = t3.subtracting(t4);
        t4 = self.y.added(to: self.z).multiplied(by: o.y.added(to: o.z));
        var x3 = t1.added(to: t2);
        t4 = t4.subtracting(x3);
        x3 = self.x.added(to: self.z).multiplied(by: o.x.added(to: o.z));
        var y3 = t0.added(to: t2);
        y3 = x3.subtracting(y3);
        var z3 = b.multiplied(by: t2);
        x3 = y3.subtracting(z3);
        z3 = x3.added(to: x3);
        x3 = x3.added(to: z3);
        z3 = t1.subtracting(x3);
        x3 = t1.added(to: x3);
        y3 = b.multiplied(by: y3);
        t1 = t2.added(to: t2);
        t2 = t1.added(to: t2);
        y3 = y3.subtracting(t2);
        y3 = y3.subtracting(t0);
        t1 = y3.added(to: y3);
        y3 = t1.added(to: y3);
        t1 = t0.added(to: t0);
        t0 = t1.added(to: t0);
        t0 = t0.subtracting(t2);
        t1 = t4.multiplied(by: y3);
        t2 = t0.multiplied(by: y3);
        y3 = x3.multiplied(by: z3);
        y3 = y3.added(to: t2);
        x3 = t3.multiplied(by: x3);
        x3 = x3.subtracting(t1);
        z3 = t4.multiplied(by: z3);
        t1 = t3.multiplied(by: t0);
        z3 = z3.added(to: t1);
        P256Point(x: x3, y: y3, z: z3)
    }

    /// `2 · self` (Renes–Costello–Batina Algorithm 6, for a = -3).
    func doubled() -> P256Point {
        let b = P256FieldElement.curveB;
        var t0 = self.x.squared();
        let t1 = self.y.squared();
        var t2 = self.z.squared();
        var t3 = self.x.multiplied(by: self.y);
        t3 = t3.added(to: t3);
        var z3 = self.x.multiplied(by: self.z);
        z3 = z3.added(to: z3);
        var y3 = b.multiplied(by: t2);
        y3 = y3.subtracting(z3);
        var x3 = y3.added(to: y3);
        y3 = x3.added(to: y3);
        x3 = t1.subtracting(y3);
        y3 = t1.added(to: y3);
        y3 = x3.multiplied(by: y3);
        x3 = x3.multiplied(by: t3);
        t3 = t2.added(to: t2);
        t2 = t2.added(to: t3);
        z3 = b.multiplied(by: z3);
        z3 = z3.subtracting(t2);
        z3 = z3.subtracting(t0);
        t3 = z3.added(to: z3);
        z3 = z3.added(to: t3);
        t3 = t0.added(to: t0);
        t0 = t3.added(to: t0);
        t0 = t0.subtracting(t2);
        t0 = t0.multiplied(by: z3);
        y3 = y3.added(to: t0);
        t0 = self.y.multiplied(by: self.z);
        t0 = t0.added(to: t0);
        z3 = t0.multiplied(by: z3);
        x3 = x3.subtracting(z3);
        z3 = t0.multiplied(by: t1);
        z3 = z3.added(to: z3);
        z3 = z3.added(to: z3);
        P256Point(x: x3, y: y3, z: z3)
    }

    /// `other` when `choice` is 1, `self` when it is 0, without branching.
    func selected(other: P256Point, when choice: UInt64) -> P256Point {
        P256Point(
            x: self.x.selected(other.x, when: choice),
            y: self.y.selected(other.y, when: choice),
            z: self.z.selected(other.z, when: choice)
        )
    }

    /// `scalar · self` for a 32-byte big-endian scalar, which may be
    /// secret. Fixed 4-bit windows: sixteen multiples are precomputed,
    /// then each nibble costs four doublings and one addition. The table
    /// entry is picked by scanning all sixteen and keeping one by mask,
    /// so neither the memory accesses nor the sequence of operations
    /// depend on the scalar.
    func multiplied(by scalar: &Slice[UInt8]) -> P256Point {
        var table: [P256Point] = [P256Point.infinity, self];
        for i in 2..<16 { table.append(table(i - 1).added(to: self)); }

        var result = P256Point.infinity;
        for byte in scalar {
            for shift in [4, 0] {
                for _ in 0..<4 { result = result.doubled(); }
                let nibble = UInt64(from: (byte >> shift) & 0x0f);
                var entry = table(0);
                for i in 1..<16 {
                    let difference = UInt64(truncating: i) ^ nibble;
                    let isMatch = 1 ^ ((difference | UInt64.zero.subtractWrapping(difference)) >> 63);
                    entry = entry.selected(table(i), when: isMatch);
                }
                result = result.added(to: entry);
            }
        }
        result
    }
}
