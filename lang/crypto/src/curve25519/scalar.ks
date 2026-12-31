module crypto.curve25519

// Arithmetic modulo the Ed25519 group order
// L = 2^252 + 27742317777372353535851937790883648493.
//
// Scalars travel as 32 little-endian bytes and are worked on as 32-bit
// limbs held in `UInt64`s, so a limb product plus carries fits one word.
// Reduction is plain binary long division: shift in one bit, subtract L
// when the result is L or more. That is 512 short iterations rather than
// a clever Barrett step, but each one does the same work whatever the
// bits are (the subtraction is always computed and then kept or dropped
// by mask), so secret nonces and keys don't leak through timing.

/// L as eight 32-bit limbs, least significant first.
func groupOrderLimbs() -> Array[UInt64] {
    [0x5cf5d3ed, 0x5812631a, 0xa2f79cd6, 0x14def9de, 0, 0, 0, 0x10000000]
}

/// Splits little-endian bytes into 32-bit limbs (the last may be partial).
func scalarLimbs(bytes: &Slice[UInt8]) -> Array[UInt64] {
    var limbs = Array[UInt64](repeating: 0, count: (bytes.count + 3) / 4);
    for i in 0..<bytes.count {
        limbs(i / 4) = limbs(i / 4) | (UInt64(from: bytes(i)) << (8 * (i % 4)));
    }
    limbs
}

/// Reduces a little-endian number of `limbs.count` 32-bit limbs modulo L
/// and returns it as 32 little-endian bytes. Constant-time in the value.
func reduceLimbs(limbs: Array[UInt64]) -> Array[UInt8] {
    let order = groupOrderLimbs();
    var r = Array[UInt64](repeating: 0, count: 8);
    var t = Array[UInt64](repeating: 0, count: 8);
    var bit = limbs.count * 32 - 1;
    while bit >= 0 {
        // r = 2r + next bit. r < L < 2^253, so this stays below 2^254.
        var carry = (limbs(bit / 32) >> (bit % 32)) & 1;
        for i in 0..<8 {
            let shifted = (r(i) << 1) | carry;
            r(i) = shifted & 0xffffffff;
            carry = shifted >> 32;
        }
        // t = r - L; the final borrow says whether r < L.
        var borrow: UInt64 = 0;
        for i in 0..<8 {
            let difference = r(i).subtractWrapping(order(i)).subtractWrapping(borrow);
            t(i) = difference & 0xffffffff;
            borrow = (difference >> 32) & 1;
        }
        // Keep t unless the subtraction borrowed.
        let keep = borrow.subtractWrapping(1);
        for i in 0..<8 {
            r(i) = r(i) ^ (keep & (r(i) ^ t(i)));
        }
        bit -= 1;
    }
    var out: [UInt8] = [];
    for i in 0..<8 {
        for j in 0..<4 { out.append(UInt8(truncating: (r(i) >> (8 * j)) & 0xff)); }
    }
    out
}

/// `bytes` (little-endian, any length up to 64) modulo L.
func reduceScalar(bytes: &Slice[UInt8]) -> Array[UInt8] {
    reduceLimbs(scalarLimbs(bytes))
}

/// `(a * b + c) mod L` for 32-byte little-endian scalars.
func multiplyAddScalars(a: &Slice[UInt8], b: &Slice[UInt8], c: &Slice[UInt8]) -> Array[UInt8] {
    let x = scalarLimbs(a);
    let y = scalarLimbs(b);
    let z = scalarLimbs(c);
    var product = Array[UInt64](repeating: 0, count: 16);
    for i in 0..<8 {
        var carry: UInt64 = 0;
        for j in 0..<8 {
            // At most (2^32-1)^2 + 2(2^32-1) = 2^64 - 1: no overflow.
            let term = product(i + j) + x(i) * y(j) + carry;
            product(i + j) = term & 0xffffffff;
            carry = term >> 32;
        }
        product(i + 8) = carry;
    }
    // a*b + c < 2^512, so the sum still fits sixteen limbs.
    var carry: UInt64 = 0;
    for i in 0..<16 {
        let addend: UInt64 = if i < 8 { z(i) } else { 0 };
        let sum = product(i) + addend + carry;
        product(i) = sum & 0xffffffff;
        carry = sum >> 32;
    }
    reduceLimbs(product)
}

/// Whether a 32-byte little-endian scalar is below L. Signatures must
/// carry a canonical S, or one signature would have several encodings.
/// Only used on public data, so it may branch.
func isCanonicalScalar(bytes: &Slice[UInt8]) -> Bool {
    let limbs = scalarLimbs(bytes);
    let order = groupOrderLimbs();
    var i: Int64 = 7;
    while i >= 0 {
        if limbs(i) < order(i) { return true; }
        if limbs(i) > order(i) { return false; }
        i -= 1;
    }
    false
}
