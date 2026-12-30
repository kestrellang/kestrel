module crypto.bytes

/// A value made of bytes: digests, tags, nonces, salts, tokens, keys.
///
/// Conforming types get hex and base64 encoding (`hexString`,
/// `base64String`), decoding (`init(hex:)?`, `init(base64:)?`) and a
/// constant-time `isEqual(to:)` from one shared
/// implementation, so declaring `: ByteValue, Equatable` makes `==`
/// timing-safe. The encoders and
/// decoders are constant-time too. Comparing `.bytes` or `.hexString`
/// directly is NOT timing-safe — compare the typed values.
public protocol ByteValue {
    /// The raw bytes.
    var bytes: Array[UInt8] { get }

    /// Builds a value from raw bytes, or null if they are invalid for
    /// this type (e.g. a nonce of the wrong length). A type that accepts
    /// any bytes can declare a plain `init(bytes:)`.
    init(bytes bytes: &Slice[UInt8])?
}

extend ByteValue {
    /// The bytes as a lowercase hexadecimal string.
    public var hexString: String { encodeHex(self.bytes) }

    /// Decodes a hexadecimal string (either case). Returns null if the
    /// string isn't valid hex or the bytes are invalid for this type.
    public init(hex hex: String)? {
        guard let some raw = decodeHex(hex) else { return null; }
        guard let some value = Self(bytes: raw) else { return null; }
        self = value;
    }

    /// The bytes as base64 (RFC 4648). Defaults to the standard, padded
    /// form; pass `.URLSafe` for tokens and URLs, `.StandardUnpadded` for
    /// PHC strings.
    public func base64String(style: Base64Style = .Standard) -> String {
        encodeBase64(self.bytes, style)
    }

    /// Decodes base64 in any `Base64Style`, padded or not. Returns null on
    /// invalid base64 or bytes invalid for this type.
    public init(base64 text: String)? {
        guard let some raw = decodeBase64(text) else { return null; }
        guard let some value = Self(bytes: raw) else { return null; }
        self = value;
    }

    /// Constant-time equality, so `==` doesn't leak through timing how
    /// many leading bytes matched.
    public func isEqual(to other: Self) -> Bool {
        constantTimeEquals(self.bytes, other.bytes)
    }
}

/// Which base64 variant `base64String` produces (RFC 4648).
public enum Base64Style {
    /// `A–Z a–z 0–9 + /`, padded with `=`: MIME, JSON, most APIs (§4).
    case Standard
    /// The standard alphabet without padding: PHC password strings.
    case StandardUnpadded
    /// `A–Z a–z 0–9 - _`, unpadded: tokens, URLs, JWT (§5).
    case URLSafe
}

/// Compares two byte arrays in time that depends only on their lengths,
/// not their contents. Prefer `==` on a `ByteValue` type.
public func constantTimeEquals(a: Array[UInt8], b: Array[UInt8]) -> Bool {
    if a.count != b.count {
        return false;
    }
    var diff: UInt8 = 0;
    for i in 0..<a.count {
        diff = diff | (a(i) ^ b(i));
    }
    return diff == 0;
}

/// All ones when `bit` is 1 and zero when it is 0: the mask that
/// constant-time code selects with instead of branching.
func bitMask(bit: UInt64) -> UInt64 {
    UInt64.zero.subtractWrapping(bit)
}

// Hex and base64 are used on keys as well as on digests, so these work by
// arithmetic on each character instead of with lookup tables or range
// branches: neither the memory accesses nor the control flow depend on
// the data, only on its length and on whether it is valid.

/// All ones when `low <= c <= high`, else zero.
func rangeMask(c: UInt64, low: UInt64, high: UInt64) -> UInt64 {
    // Each difference wraps, setting bit 63, exactly when its bound holds.
    let aboveLow = low.subtractWrapping(1).subtractWrapping(c);
    let belowHigh = c.subtractWrapping(high.addWrapping(1));
    bitMask((aboveLow & belowHigh) >> 63)
}

func encodeHex(bytes: Array[UInt8]) -> String {
    var ascii: [UInt8] = [];
    for b in bytes {
        ascii.append(hexDigit(UInt64(from: b >> 4)));
        ascii.append(hexDigit(UInt64(from: b & 0x0f)));
    }
    String(fromUtf8Unchecked: ascii)
}

/// '0' + n, plus the 39 that separates '9' + 1 from 'a' when n > 9.
func hexDigit(n: UInt64) -> UInt8 {
    UInt8(truncating: n.addWrapping(0x30).addWrapping(rangeMask(n, 10, 15) & 39))
}

func decodeHex(hex: String) -> Array[UInt8]? {
    let digits = hex.toBytes();
    if digits.count % 2 != 0 { return null; }
    var result: [UInt8] = [];
    var invalid: UInt64 = 0;
    for i in 0..<(digits.count / 2) {
        let high = hexValue(UInt64(from: digits(2 * i)));
        let low = hexValue(UInt64(from: digits(2 * i + 1)));
        invalid = invalid | high | low;
        result.append(UInt8(truncating: (high << 4) | (low & 0x0f)));
    }
    // An invalid digit sets bits above the low four.
    if invalid >> 4 != 0 { return null; }
    result
}

/// The value of one ASCII hex digit (either case); all ones if `c` isn't
/// one.
func hexValue(c: UInt64) -> UInt64 {
    let digit = rangeMask(c, 0x30, 0x39);
    let lower = rangeMask(c, 0x61, 0x66);
    let upper = rangeMask(c, 0x41, 0x46);
    (digit & c.subtractWrapping(0x30)) | (lower & c.subtractWrapping(0x57)) | (upper & c.subtractWrapping(0x37))
        | !(digit | lower | upper)
}

func encodeBase64(bytes: Array[UInt8], style: Base64Style) -> String {
    let isURLSafe = match style { .URLSafe => true, _ => false };
    let isPadded = match style { .Standard => true, _ => false };

    var ascii: [UInt8] = [];
    var i: Int64 = 0;
    // Each 3 input bytes become 4 output characters of 6 bits each.
    while i < bytes.count {
        let available = bytes.count - i;
        var group = UInt64(from: bytes(i)) << 16;
        if available > 1 { group = group | (UInt64(from: bytes(i + 1)) << 8); }
        if available > 2 { group = group | UInt64(from: bytes(i + 2)); }
        ascii.append(base64Digit((group >> 18) & 63, isURLSafe));
        ascii.append(base64Digit((group >> 12) & 63, isURLSafe));
        // A 1- or 2-byte tail becomes 2 or 3 characters, plus `=` to fill 4.
        if available > 1 { ascii.append(base64Digit((group >> 6) & 63, isURLSafe)); }
        else if isPadded { ascii.append(0x3d); }
        if available > 2 { ascii.append(base64Digit(group & 63, isURLSafe)); }
        else if isPadded { ascii.append(0x3d); }
        i += 3;
    }
    String(fromUtf8Unchecked: ascii)
}

/// The base64 character for a 6-bit value.
func base64Digit(n: UInt64, isURLSafe: Bool) -> UInt8 {
    let upper = rangeMask(n, 0, 25) & n.addWrapping(0x41);
    let lower = rangeMask(n, 26, 51) & n.addWrapping(0x61 - 26);
    let digit = rangeMask(n, 52, 61) & n.subtractWrapping(52 - 0x30);
    let (char62, char63): (UInt64, UInt64) = if isURLSafe { (0x2d, 0x5f) } else { (0x2b, 0x2f) };
    UInt8(truncating: upper | lower | digit | (rangeMask(n, 62, 62) & char62) | (rangeMask(n, 63, 63) & char63))
}

/// Decodes any `Base64Style`. Rejects characters outside both alphabets,
/// misplaced or excess `=`, impossible lengths, and non-zero leftover bits
/// (so each byte string has exactly one accepted encoding per style).
/// `standardOnly` also rejects the URL-safe `-` and `_`.
func decodeBase64(text: String, standardOnly standardOnly: Bool = false) -> Array[UInt8]? {
    let chars = text.toBytes();
    var end = chars.count;
    while end > 0 and chars.count - end < 3 and chars(end - 1) == 0x3d { end -= 1; }
    let padding = chars.count - end;
    if padding > 2 { return null; }
    if padding > 0 and chars.count % 4 != 0 { return null; }
    if end % 4 == 1 { return null; }

    var result: [UInt8] = [];
    var invalid: UInt64 = 0;
    var buffer: UInt64 = 0;
    var bits: Int64 = 0;
    for i in 0..<end {
        let value = base64Value(UInt64(from: chars(i)), standardOnly);
        invalid = invalid | value;
        buffer = (buffer << 6) | (value & 63);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            result.append(UInt8(truncating: buffer >> bits));
            buffer = buffer & !((!UInt64.zero) << bits);
        }
    }
    if invalid >> 6 != 0 or buffer != 0 { return null; }
    result
}

/// The 6-bit value of one base64 character from either alphabet; all ones
/// if `c` isn't one.
func base64Value(c: UInt64, standardOnly: Bool) -> UInt64 {
    let upper = rangeMask(c, 0x41, 0x5a);
    let lower = rangeMask(c, 0x61, 0x7a);
    let digit = rangeMask(c, 0x30, 0x39);
    let urlSafe: UInt64 = if standardOnly { 0 } else { !UInt64.zero };
    let is62 = rangeMask(c, 0x2b, 0x2b) | (rangeMask(c, 0x2d, 0x2d) & urlSafe);
    let is63 = rangeMask(c, 0x2f, 0x2f) | (rangeMask(c, 0x5f, 0x5f) & urlSafe);
    (upper & c.subtractWrapping(0x41)) | (lower & c.subtractWrapping(0x61 - 26)) | (digit & c.addWrapping(52 - 0x30))
        | (is62 & 62) | (is63 & 63)
        | !(upper | lower | digit | is62 | is63)
}
