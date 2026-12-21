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

/// Compresses palette indices with GIF's LZW at `minimumCodeSize` bits
/// (2 to 8). Starts with a clear code, clears again when the table fills,
/// and ends with the end code.
func compressLzw(indices: Array[UInt8], minimumCodeSize: Int64) -> Array[UInt8] {
    let clear: Int64 = 1 << minimumCodeSize;
    let endCode = clear + 1;
    // The table maps (prefix code << 8 | byte) to a code, open addressing.
    let slots: Int64 = 8192;
    let mask = slots - 1;
    var keys = Array[Int64](repeating: -1, count: slots);
    var codes = Array[Int64](repeating: 0, count: slots);
    var writer = LzwBitWriter();
    var size = minimumCodeSize + 1;
    var next = endCode + 1;
    writer.put(clear, size);
    if indices.count == 0 {
        writer.put(endCode, size);
        return writer.finish();
    }
    var current = Int64(from: indices(0));
    for i in 1..<indices.count {
        let symbol = Int64(from: indices(i));
        let key = (current << 8) | symbol;
        var slot = ((key * 2654435761) >> 13) & mask;
        while keys(slot) >= 0 and keys(slot) != key { slot = (slot + 1) & mask; }
        if keys(slot) == key {
            current = codes(slot);
            continue;
        }
        writer.put(current, size);
        // The decoder adds each entry one code later, so it widens its
        // codes after entry 2^size - 1 while the encoder widens after 2^size.
        keys(slot) = key;
        codes(slot) = next;
        if next == (1 << size) and size < 12 { size = size + 1; }
        next = next + 1;
        if next == 4096 {
            writer.put(clear, size);
            for s in 0..<slots { keys(s) = -1; }
            size = minimumCodeSize + 1;
            next = endCode + 1;
        }
        current = symbol;
    }
    writer.put(current, size);
    // The decoder adds an entry for the last code before reading the end code.
    if next == (1 << size) and size < 12 { size = size + 1; }
    writer.put(endCode, size);
    writer.finish()
}

/// Packs codes least-significant bit first.
struct LzwBitWriter {
    var out: Array[UInt8];
    var buffer: Int64;
    var bits: Int64;

    init() {
        self.out = [];
        self.buffer = 0;
        self.bits = 0;
    }

    mutating func put(code: Int64, size: Int64) {
        self.buffer = self.buffer | (code << self.bits);
        self.bits = self.bits + size;
        while self.bits >= 8 {
            self.out.append(UInt8(truncating: self.buffer));
            self.buffer = self.buffer >> 8;
            self.bits = self.bits - 8;
        }
    }

    consuming func finish() -> Array[UInt8] {
        if self.bits > 0 { self.out.append(UInt8(truncating: self.buffer)); }
        self.out
    }
}
