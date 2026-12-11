module images.gif

// GIF's variable-width LZW (codes packed least-significant bit first, up
// to 12 bits, with clear and end codes).

/// Expands one frame's LZW data into palette indices. Stops at the end
/// code, the end of the data, or `limit` indices. Returns "" on success or
/// an error message.
func decompressLzw(data: Array[UInt8], minimumCodeSize: Int64, limit: Int64, mutating out: Array[UInt8]) -> String {
    if minimumCodeSize < 2 or minimumCodeSize > 11 { return "bad LZW code size"; }
    let clear: Int64 = 1 << minimumCodeSize;
    let endCode = clear + 1;
    // Each code is a prefix code plus a final byte; `lengths` caches the
    // expanded length so a code can be written back to front.
    var prefix = Array[Int64](repeating: 0, count: 4096);
    var suffix = Array[UInt8](repeating: 0, count: 4096);
    var lengths = Array[Int64](repeating: 0, count: 4096);
    var firsts = Array[UInt8](repeating: 0, count: 4096);
    var stack = Array[UInt8](repeating: 0, count: 4096);
    for i in 0..<clear {
        suffix(i) = UInt8(truncating: i);
        firsts(i) = UInt8(truncating: i);
        lengths(i) = 1;
    }
    var size = minimumCodeSize + 1;
    var next = endCode + 1;
    var previous: Int64 = -1;
    var buffer: Int64 = 0;
    var bits: Int64 = 0;
    var at: Int64 = 0;
    out.reserveCapacity(limit);
    while out.count < limit {
        while bits < size {
            if at >= data.count { return ""; }
            buffer = buffer | (Int64(from: data(at)) << bits);
            at = at + 1;
            bits = bits + 8;
        }
        let code = buffer & ((1 << size) - 1);
        buffer = buffer >> size;
        bits = bits - size;
        if code == clear {
            size = minimumCodeSize + 1;
            next = endCode + 1;
            previous = -1;
            continue;
        }
        if code == endCode { return ""; }
        if previous < 0 {
            if code >= clear { return "LZW code before any data"; }
            out.append(suffix(code));
            previous = code;
            continue;
        }
        if code > next { return "bad LZW code"; }
        // The code's first byte ends the new table entry; for the code
        // being defined right now it's the previous code's first byte.
        var first = firsts(previous);
        if code < next { first = firsts(code); }
        if next < 4096 {
            prefix(next) = previous;
            suffix(next) = first;
            firsts(next) = firsts(previous);
            lengths(next) = lengths(previous) + 1;
            next = next + 1;
            if next == (1 << size) and size < 12 { size = size + 1; }
        }
        // Expand back to front, then append what fits.
        let length = lengths(code);
        var c = code;
        var i = length - 1;
        while i >= 0 {
            stack(i) = suffix(c);
            c = prefix(c);
            i = i - 1;
        }
        var take = length;
        if take > limit - out.count { take = limit - out.count; }
        for j in 0..<take { out.append(stack(j)); }
        previous = code;
    }
    ""
}
