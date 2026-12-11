module bignum

// Unsigned magnitude arithmetic shared by `BigInt` and `Decimal`.
//
// A magnitude is an `Array[UInt64]` of base-2^32 digits ("limbs"), least
// significant first, with no zero limbs at the top; zero is the empty array.
// Each limb holds only 32 bits so that a limb product plus two carries fits
// in one `UInt64` (`(2^32-1)^2 + 2(2^32-1) = 2^64-1`) and the algorithms
// below need no 128-bit helpers.

/// Low-32-bit mask for one limb.
func limbMask() -> UInt64 { 0xFFFFFFFF }

/// The limb base, 2^32.
func limbBase() -> UInt64 { 0x100000000 }

/// Below this many limbs in the shorter operand, schoolbook multiplication
/// beats Karatsuba's extra additions.
func karatsubaThreshold() -> Int64 { 32 }

/// Drops zero limbs from the top so the representation is canonical.
func magNormalize(mutating a: Array[UInt64]) {
    while a.count > 0 and a(a.count - 1) == 0 {
        let _ = a.popLast();
    }
}

/// The magnitude of a single `UInt64`.
func magFromUInt64(value: UInt64) -> Array[UInt64] {
    var r: Array[UInt64] = [];
    if value == 0 { return r; }
    r.append(value & limbMask());
    let high = value >> 32;
    if high != 0 { r.append(high); }
    r
}

/// The low 64 bits of `a`.
func magLow64(a: Array[UInt64]) -> UInt64 {
    if a.count == 0 { return 0; }
    if a.count == 1 { return a(0); }
    (a(1) << 32) | a(0)
}

/// Compares two magnitudes: -1, 0 or 1.
func magCompare(a: Array[UInt64], b: Array[UInt64]) -> Int64 {
    if a.count != b.count {
        return if a.count < b.count { -1 } else { 1 };
    }
    var i = a.count - 1;
    while i >= 0 {
        let x = a(i);
        let y = b(i);
        if x != y {
            return if x < y { -1 } else { 1 };
        }
        i = i - 1;
    }
    0
}

/// `a + b`.
func magAdd(a: Array[UInt64], b: Array[UInt64]) -> Array[UInt64] {
    let n = if a.count > b.count { a.count } else { b.count };
    var r = Array[UInt64](capacity: n + 1);
    var carry: UInt64 = 0;
    for i in 0..<n {
        var s = carry;
        if i < a.count { s = s + a(i); }
        if i < b.count { s = s + b(i); }
        r.append(s & limbMask());
        carry = s >> 32;
    }
    if carry != 0 { r.append(carry); }
    r
}

/// `a - b`; requires `a >= b`.
func magSub(a: Array[UInt64], b: Array[UInt64]) -> Array[UInt64] {
    var r = Array[UInt64](capacity: a.count);
    var borrow: UInt64 = 0;
    for i in 0..<a.count {
        let bi: UInt64 = if i < b.count { b(i) } else { 0 };
        // Work in [0, 2^33) by lending a base up front, so nothing wraps.
        let d = a(i) + limbBase() - bi - borrow;
        r.append(d & limbMask());
        borrow = if d < limbBase() { 1 } else { 0 };
    }
    magNormalize(r);
    r
}

/// `a + small`, for a single limb-sized `small`.
func magAddSmall(a: Array[UInt64], small: UInt64) -> Array[UInt64] {
    magAdd(a, magFromUInt64(small))
}

/// `a * small + addend` in place, for limb-sized `small` and `addend`.
/// The workhorse of parsing: one call per chunk of digits.
func magMulSmallAdd(mutating a: Array[UInt64], small: UInt64, addend: UInt64) {
    var carry = addend;
    for i in 0..<a.count {
        let t = a(i) * small + carry;
        a(i) = t & limbMask();
        carry = t >> 32;
    }
    if carry != 0 { a.append(carry); }
    magNormalize(a);
}

/// Schoolbook `a * b`, O(n·m).
func magMulSchool(a: Array[UInt64], b: Array[UInt64]) -> Array[UInt64] {
    if a.count == 0 or b.count == 0 { return []; }
    var r = Array[UInt64](repeating: 0, count: a.count + b.count);
    for i in 0..<a.count {
        let ai = a(i);
        if ai == 0 { continue; }
        var carry: UInt64 = 0;
        for j in 0..<b.count {
            let t = ai * b(j) + r(i + j) + carry;
            r(i + j) = t & limbMask();
            carry = t >> 32;
        }
        r(i + b.count) = carry;
    }
    magNormalize(r);
    r
}

/// Limbs `from..<to` of `a` (clamped), normalized.
func magLimbs(a: Array[UInt64], from start: Int64, to end: Int64) -> Array[UInt64] {
    let stop = if end < a.count { end } else { a.count };
    var r: Array[UInt64] = [];
    var i = start;
    while i < stop {
        r.append(a(i));
        i = i + 1;
    }
    magNormalize(r);
    r
}

/// Adds `b * 2^(32·shift)` into `r` in place, growing `r` as needed.
func magAddShifted(mutating r: Array[UInt64], b: Array[UInt64], shift: Int64) {
    while r.count < shift + b.count { r.append(0); }
    var carry: UInt64 = 0;
    var i: Int64 = 0;
    while i < b.count or carry != 0 {
        if shift + i == r.count { r.append(0); }
        var s = r(shift + i) + carry;
        if i < b.count { s = s + b(i); }
        r(shift + i) = s & limbMask();
        carry = s >> 32;
        i = i + 1;
    }
}

/// `a * b`, switching to Karatsuba once both operands are large and of
/// similar size (lopsided products gain nothing from splitting).
func magMul(a: Array[UInt64], b: Array[UInt64]) -> Array[UInt64] {
    let small = if a.count < b.count { a.count } else { b.count };
    let large = if a.count < b.count { b.count } else { a.count };
    if small < karatsubaThreshold() or small * 2 < large {
        return magMulSchool(a, b);
    }
    // a = a1·B^h + a0, b = b1·B^h + b0;
    // ab = z2·B^2h + (( a0+a1)(b0+b1) - z2 - z0)·B^h + z0.
    let half = large / 2;
    let a0 = magLimbs(a, from: 0, to: half);
    let a1 = magLimbs(a, from: half, to: a.count);
    let b0 = magLimbs(b, from: 0, to: half);
    let b1 = magLimbs(b, from: half, to: b.count);
    let z0 = magMul(a0, b0);
    let z2 = magMul(a1, b1);
    let mid = magMul(magAdd(a0, a1), magAdd(b0, b1));
    let z1 = magSub(magSub(mid, z0), z2);
    var r = z0;
    magAddShifted(r, z1, half);
    magAddShifted(r, z2, half * 2);
    magNormalize(r);
    r
}

/// `a << bits`.
func magShiftLeft(a: Array[UInt64], bits: Int64) -> Array[UInt64] {
    if a.count == 0 { return []; }
    let limbShift = bits / 32;
    let bitShift = bits % 32;
    var r = Array[UInt64](repeating: 0, count: limbShift);
    if bitShift == 0 {
        r.append(contentsOf: a.asSlice());
        return r;
    }
    var carry: UInt64 = 0;
    for i in 0..<a.count {
        let v = (a(i) << bitShift) | carry;
        r.append(v & limbMask());
        carry = v >> 32;
    }
    if carry != 0 { r.append(carry); }
    r
}

/// `a >> bits` (floor, as magnitudes are non-negative).
func magShiftRight(a: Array[UInt64], bits: Int64) -> Array[UInt64] {
    let limbShift = bits / 32;
    let bitShift = bits % 32;
    if limbShift >= a.count { return []; }
    var r = Array[UInt64](capacity: a.count - limbShift);
    var i = limbShift;
    while i < a.count {
        var v = a(i) >> bitShift;
        if bitShift != 0 and i + 1 < a.count {
            v = v | ((a(i + 1) << (32 - bitShift)) & limbMask());
        }
        r.append(v);
        i = i + 1;
    }
    magNormalize(r);
    r
}

/// Whether any of the low `bits` bits of `a` is set.
func magHasLowBits(a: Array[UInt64], bits: Int64) -> Bool {
    let limbs = bits / 32;
    var i: Int64 = 0;
    while i < limbs and i < a.count {
        if a(i) != 0 { return true; }
        i = i + 1;
    }
    if limbs >= a.count { return false; }
    let rest = bits % 32;
    if rest == 0 { return false; }
    let one: UInt64 = 1;
    (a(limbs) & ((one << rest) - 1)) != 0
}

/// Number of significant bits; 0 for zero.
func magBitLength(a: Array[UInt64]) -> Int64 {
    if a.count == 0 { return 0; }
    let top = a(a.count - 1);
    (a.count - 1) * 32 + (64 - top.leadingZeros)
}

/// `(a / d, a % d)` for a single nonzero limb `d`.
func magDivSmall(a: Array[UInt64], d: UInt64) -> (Array[UInt64], UInt64) {
    var q = Array[UInt64](repeating: 0, count: a.count);
    var rem: UInt64 = 0;
    var i = a.count - 1;
    while i >= 0 {
        let cur = (rem << 32) | a(i);
        q(i) = cur / d;
        rem = cur % d;
        i = i - 1;
    }
    magNormalize(q);
    (q, rem)
}

/// `(a / b, a % b)` for nonzero `b`, by Knuth's Algorithm D
/// (TAOCP vol. 2, 4.3.1).
func magDivMod(a: Array[UInt64], b: Array[UInt64]) -> (Array[UInt64], Array[UInt64]) {
    if magCompare(a, b) < 0 { return ([], a); }
    if b.count == 1 {
        let (q, r) = magDivSmall(a, b(0));
        return (q, magFromUInt64(r));
    }
    // D1: scale so the divisor's top limb has its high bit set; this keeps
    // each trial quotient within 2 of the true digit.
    let shift = b(b.count - 1).leadingZeros - 32;
    let v = magShiftLeft(b, shift);
    var u = magShiftLeft(a, shift);
    if u.count == a.count { u.append(0); }
    let n = v.count;
    let m = u.count - n;
    var q = Array[UInt64](repeating: 0, count: m);
    let vTop = v(n - 1);
    let vNext = v(n - 2);
    var j = m - 1;
    while j >= 0 {
        // D3: estimate the digit from the top two limbs, then refine with
        // the third so it overshoots by at most one.
        let num = (u(j + n) << 32) | u(j + n - 1);
        var qhat = num / vTop;
        var rhat = num % vTop;
        loop {
            if qhat < limbBase() {
                if rhat >= limbBase() { break; }
                if qhat * vNext <= ((rhat << 32) | u(j + n - 2)) { break; }
            }
            qhat = qhat - 1;
            rhat = rhat + vTop;
        }
        // D4: u[j..j+n] -= qhat·v.
        var borrow: UInt64 = 0;
        var carry: UInt64 = 0;
        for i in 0..<n {
            let p = qhat * v(i) + carry;
            carry = p >> 32;
            let d = u(i + j) + limbBase() - (p & limbMask()) - borrow;
            u(i + j) = d & limbMask();
            borrow = if d < limbBase() { 1 } else { 0 };
        }
        let top = u(j + n) + limbBase() - carry - borrow;
        u(j + n) = top & limbMask();
        // D5/D6: a negative result means qhat was one too big; add v back.
        if top < limbBase() {
            qhat = qhat - 1;
            var c: UInt64 = 0;
            for i in 0..<n {
                let s = u(i + j) + v(i) + c;
                u(i + j) = s & limbMask();
                c = s >> 32;
            }
            u(j + n) = (u(j + n) + c) & limbMask();
        }
        q(j) = qhat;
        j = j - 1;
    }
    magNormalize(q);
    // D8: unscale the remainder.
    let r = magShiftRight(magLimbs(u, from: 0, to: n), shift);
    (q, r)
}
