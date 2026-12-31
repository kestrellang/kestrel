module brotli

// The static dictionary and its word transforms (RFC 7932 section 8).

/// Byte `index` of the static dictionary, decoded from its base64 form.
func dictionaryByte(index: Int64) -> UInt8 {
    let text = dictionaryBase64.bytes;
    let base = (index / 3) * 4;
    var group: Int64 = 0;
    for k in 0..<4 {
        group = (group << 6) | base64Value(text(base + k));
    }
    UInt8(truncating: (group >> (16 - 8 * (index % 3))) & 255)
}

/// The 6-bit value of a base64 character; `=` padding counts as 0.
func base64Value(char: UInt8) -> Int64 {
    let c = Int64(from: char);
    if c >= 65 and c <= 90 { return c - 65 }
    if c >= 97 and c <= 122 { return c - 71 }
    if c >= 48 and c <= 57 { return c + 4 }
    if c == 43 { return 62 }
    if c == 47 { return 63 }
    0
}

/// Appends `word` to `out` through transform `id`: prefix, the word with
/// its type applied, suffix.
func appendTransformed(mutating out: Array[UInt8], word: &Array[UInt8], id: Int64) {
    appendHex(out, transformPrefixes(id));
    let kind = transformTypes(id);
    var start: Int64 = 0;
    var end = word.count;
    if kind >= 1 and kind <= 9 {
        end = if kind > end { 0 } else { end - kind };
    } else if kind >= 12 and kind <= 20 {
        start = if kind - 11 > end { end } else { kind - 11 };
    }
    let first = out.count;
    out.append(contentsOf: word(start..<end));
    if kind == 10 {
        uppercase(out, first);
    } else if kind == 11 {
        var at = first;
        while at < out.count {
            at = at + uppercase(out, at);
        }
    }
    appendHex(out, transformSuffixes(id));
}

/// Uppercases the UTF-8 character at `out(at)` the way RFC 7932 does
/// (ASCII letters, and a bit flip in two- and three-byte sequences);
/// returns how many bytes it covered.
func uppercase(mutating out: Array[UInt8], at: Int64) -> Int64 {
    if at >= out.count { return 1 }
    let c = out(at);
    if c < 192 {
        if c >= 97 and c <= 122 {
            out(at) = c ^ 32;
        }
        return 1
    }
    if c < 224 {
        if at + 1 < out.count {
            out(at + 1) = out(at + 1) ^ 32;
        }
        return 2
    }
    if at + 2 < out.count {
        out(at + 2) = out(at + 2) ^ 5;
    }
    3
}

/// Appends the bytes spelled by lowercase hex `text`.
func appendHex(mutating out: Array[UInt8], text: &String) {
    let digits = text.bytes;
    var i: Int64 = 0;
    while i + 1 < digits.count {
        out.append(UInt8(truncating: hexValue(digits(i)) * 16 + hexValue(digits(i + 1))));
        i = i + 2;
    }
}

/// The value of a lowercase hex digit.
func hexValue(digit: UInt8) -> Int64 {
    let d = Int64(from: digit);
    if d >= 97 { d - 87 } else { d - 48 }
}
