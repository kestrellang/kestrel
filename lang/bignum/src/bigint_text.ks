module bignum

// Parsing and printing `BigInt` in any radix from 2 to 36.

/// The value of an ASCII digit or letter (case-insensitive) or 99 if neither.
func digitValue(byte: UInt8) -> Int64 {
    let b = Int64(from: byte);
    if b >= 48 and b <= 57 { return b - 48; }
    if b >= 97 and b <= 122 { return b - 87; }
    if b >= 65 and b <= 90 { return b - 55; }
    99
}

/// The largest `k` with `radix^k < 2^32`, and `radix^k`: how many digits fit
/// in one limb-sized chunk.
func chunkFor(radix: Int64) -> (Int64, UInt64) {
    let r = UInt64(truncating: radix);
    var power: UInt64 = r;
    var k: Int64 = 1;
    while power * r < limbBase() {
        power = power * r;
        k = k + 1;
    }
    (k, power)
}

/// Parses digits (and `_` separators) of `bytes(start..<end)` in `radix`.
/// `null` on an empty run or a bad digit.
func magParse(bytes: &Slice[UInt8], start: Int64, end: Int64, radix: Int64) -> Array[UInt64]? {
    let (k, power) = chunkFor(radix);
    var mag: Array[UInt64] = [];
    var chunk: UInt64 = 0;
    var chunkDigits: Int64 = 0;
    var digits: Int64 = 0;
    var i = start;
    while i < end {
        let byte = bytes(i);
        i = i + 1;
        if byte == 95 { continue; }
        let d = digitValue(byte);
        if d >= radix { return null; }
        chunk = chunk * UInt64(truncating: radix) + UInt64(truncating: d);
        chunkDigits = chunkDigits + 1;
        digits = digits + 1;
        if chunkDigits == k {
            magMulSmallAdd(mag, power, chunk);
            chunk = 0;
            chunkDigits = 0;
        }
    }
    if digits == 0 { return null; }
    if chunkDigits > 0 {
        var scale: UInt64 = 1;
        for _ in 0..<chunkDigits { scale = scale * UInt64(truncating: radix); }
        magMulSmallAdd(mag, scale, chunk);
    }
    .Some(mag)
}

/// The digits of `mag` in `radix`, most significant first, after an
/// optional `-`; "0" for zero.
func magToDigits(mag: Array[UInt64], radix: Int64, uppercase: Bool, negative: Bool) -> String {
    let letterBase: Int64 = if uppercase { 55 } else { 87 };
    let (k, power) = chunkFor(radix);
    let r = UInt64(truncating: radix);
    // Peel off chunks of k digits, least significant first, writing each
    // chunk's digits backwards; reverse once at the end.
    var reversed: Array[UInt8] = [];
    var rest = mag;
    while rest.count > 0 {
        let (q, chunkValue) = magDivSmall(rest, power);
        rest = q;
        var c = chunkValue;
        var written: Int64 = 0;
        // Interior chunks keep their leading zeros; the top one doesn't.
        while written < k and (c != 0 or rest.count > 0) {
            let d = Int64(truncating: c % r);
            let code = if d < 10 { d + 48 } else { d + letterBase };
            reversed.append(UInt8(truncating: code));
            c = c / r;
            written = written + 1;
        }
    }
    if reversed.count == 0 { reversed.append(48); }
    if negative { reversed.append(45); }
    reversed.reverse();
    String(fromUtf8Unchecked: reversed.asSlice())
}

extend BigInt {
    /// @name Parse
    /// Parses a decimal integer, or a hex, octal or binary one with a
    /// `0x`, `0o` or `0b` prefix. A leading `+` or `-` and `_` separators
    /// between digits are allowed. `null` for anything else.
    ///
    /// ```
    /// BigInt(parsing: "-123_456_789_012_345_678_901");
    /// BigInt(parsing: "0xdead_beef");
    /// ```
    public init(parsing text: &StringSlice)? {
        let bytes = text.bytes;
        var i: Int64 = 0;
        var negative = false;
        if bytes.count > 0 and (bytes(0) == 43 or bytes(0) == 45) {
            negative = bytes(0) == 45;
            i = 1;
        }
        var radix: Int64 = 10;
        if i + 1 < bytes.count and bytes(i) == 48 {
            let marker = bytes(i + 1);
            if marker == 120 or marker == 88 { radix = 16; }
            if marker == 111 or marker == 79 { radix = 8; }
            if marker == 98 or marker == 66 { radix = 2; }
            if radix != 10 { i = i + 2; }
        }
        guard let .Some(mag) = magParse(bytes, i, bytes.count, radix) else { return null; }
        self = BigInt(negative: negative, limbs: mag);
    }

    /// @name Parse Radix
    /// Parses an integer in `radix` (2 through 36) with no prefix. Letters
    /// are case-insensitive. A leading `+` or `-` and `_` separators are
    /// allowed. `null` for a bad radix or digit.
    ///
    /// ```
    /// BigInt(parsing: "zz", radix: 36);   // 1295
    /// ```
    public init(parsing text: &StringSlice, radix radix: Int64)? {
        if radix < 2 or radix > 36 { return null; }
        let bytes = text.bytes;
        var i: Int64 = 0;
        var negative = false;
        if bytes.count > 0 and (bytes(0) == 43 or bytes(0) == 45) {
            negative = bytes(0) == 45;
            i = 1;
        }
        guard let .Some(mag) = magParse(bytes, i, bytes.count, radix) else { return null; }
        self = BigInt(negative: negative, limbs: mag);
    }

    /// The value written in `radix` (2 through 36), with a `-` when
    /// negative and no prefix.
    ///
    /// ```
    /// BigInt(from: -255).toString(radix: 16);   // "-ff"
    /// ```
    public func toString(radix radix: Int64 = 10, uppercase uppercase: Bool = false) -> String {
        magToDigits(self.limbs, radix, uppercase, self.negative)
    }
}

extend BigInt: Formattable {
    /// Formats in the options' radix (`x`, `X`, `o`, `b`), with `#` adding
    /// the `0x`/`0o`/`0b` prefix, and the usual width, fill, alignment and
    /// sign handling.
    ///
    /// ```
    /// let n: BigInt = "123456789012345678901234567890";
    /// "\(n)";        // "123456789012345678901234567890"
    /// "\(n:#x)";     // "0x18ee90ff6c373e0ee4e3f0ad2"
    /// "\(n:>32)";    // "  123456789012345678901234567890"
    /// ```
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        var radix = options.radix;
        if radix < 2 or radix > 36 { radix = 10; }
        let digits = magToDigits(self.limbs, radix, options.uppercase, false);
        var prefix = "";
        if options.alternate {
            if radix == 2 { prefix = "0b"; }
            if radix == 8 { prefix = "0o"; }
            if radix == 16 { prefix = "0x"; }
        }
        writer.padIntegral(nonNegative: self.negative == false, prefix: prefix, digits: digits, options);
    }
}
