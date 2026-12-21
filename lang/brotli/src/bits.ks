module brotli

// Bit input and prefix codes (RFC 7932 sections 2 and 3).

/// Reads bits least-significant first from buffered input. Running out is
/// `NeedInput`, which the decoder answers by rolling back to the start of
/// the meta-block and waiting for more.
struct BitReader {
    var bytes: Array[UInt8]
    /// Next bit to read, counted from the start of `bytes`.
    var position: Int64

    init() {
        self.bytes = [];
        self.position = 0;
    }

    /// Bits not yet read.
    var available: Int64 { self.bytes.count * 8 - self.position }

    /// Reads `count` bits (at most 32) as an unsigned number.
    mutating func read(count: Int64) -> Result[Int64, BrotliError] {
        if count == 0 { return .Ok(0) }
        if self.available < count { return .Err(.NeedInput) }
        var value: Int64 = 0;
        var got: Int64 = 0;
        while got < count {
            let byte = Int64(from: unsafe self.bytes(unchecked: self.position >> 3));
            let offset = self.position & 7;
            var take = 8 - offset;
            if take > count - got { take = count - got; }
            value = value | (((byte >> offset) & ((1 << take) - 1)) << got);
            got = got + take;
            self.position = self.position + take;
        }
        .Ok(value)
    }

    /// One bit.
    mutating func bit() -> Result[Int64, BrotliError] {
        if self.position >= self.bytes.count * 8 { return .Err(.NeedInput) }
        let byte = Int64(from: unsafe self.bytes(unchecked: self.position >> 3));
        let value = (byte >> (self.position & 7)) & 1;
        self.position = self.position + 1;
        .Ok(value)
    }

    /// Skips to the next byte boundary. The skipped bits must be zero.
    mutating func alignToByte() -> Result[(), BrotliError] {
        let pad = (8 - (self.position & 7)) & 7;
        if try self.read(pad) != 0 { return .Err(.InvalidPadding) }
        .Ok(())
    }

    /// Drops whole bytes already read, so the buffer doesn't grow without
    /// bound.
    mutating func compact() {
        let whole = self.position >> 3;
        if whole < 65536 { return }
        var rest = Array[UInt8](capacity: self.bytes.count - whole);
        rest.append(contentsOf: self.bytes(whole..));
        self.bytes = rest;
        self.position = self.position - whole * 8;
    }
}

/// A canonical prefix code, decoded a bit at a time from code lengths
/// (the `puff` method): `counts(len)` codes of each length, and the
/// symbols in code order.
struct PrefixCode {
    var counts: Array[Int64]
    var symbols: Array[Int64]
    /// Set for a code with one symbol, which takes no bits.
    var single: Int64

    /// The code for `lengths(symbol)`, 0 meaning unused.
    static func build(lengths: &Array[Int64]) -> PrefixCode {
        var counts = Array[Int64](repeating: 0, count: 16);
        var used: Int64 = 0;
        var last: Int64 = 0;
        for symbol in 0..<lengths.count {
            let len = lengths(symbol);
            if len > 0 {
                counts(len) = counts(len) + 1;
                used = used + 1;
                last = symbol;
            }
        }
        var offsets = Array[Int64](repeating: 0, count: 16);
        for len in 1..<15 {
            offsets(len + 1) = offsets(len) + counts(len);
        }
        var symbols = Array[Int64](repeating: 0, count: used);
        for symbol in 0..<lengths.count {
            let len = lengths(symbol);
            if len > 0 {
                symbols(offsets(len)) = symbol;
                offsets(len) = offsets(len) + 1;
            }
        }
        PrefixCode(counts: counts, symbols: symbols, single: if used == 1 { last } else { -1 })
    }

    /// The next symbol from `reader`.
    func decode(mutating reader: BitReader) -> Result[Int64, BrotliError] {
        if self.single >= 0 { return .Ok(self.single) }
        var code: Int64 = 0;
        var first: Int64 = 0;
        var index: Int64 = 0;
        for len in 1..<16 {
            code = code | try reader.bit();
            let count = unsafe self.counts(unchecked: len);
            if code - count < first {
                return .Ok(unsafe self.symbols(unchecked: index + code - first))
            }
            index = index + count;
            first = (first + count) << 1;
            code = code << 1;
        }
        .Err(.InvalidPrefixCode)
    }
}

/// Order the code-length code lengths are sent in (RFC 7932 section 3.5).
let codeLengthOrder: Array[Int64] = [1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15]

/// Reads a prefix code over `alphabetSize` symbols (section 3.4 simple,
/// 3.5 complex).
func readPrefixCode(mutating reader: BitReader, alphabetSize: Int64) -> Result[PrefixCode, BrotliError] {
    var lengths = Array[Int64](repeating: 0, count: alphabetSize);
    let hskip = try reader.read(2);
    if hskip == 1 {
        try readSimpleLengths(reader, alphabetSize, lengths);
        return .Ok(PrefixCode.build(lengths))
    }
    // Complex: code lengths of the code-length alphabet, each in a fixed
    // variable-length code, skipping the first `hskip`.
    var clLengths = Array[Int64](repeating: 0, count: 18);
    var space: Int64 = 32;
    var nonZero: Int64 = 0;
    var i = hskip;
    while i < 18 and space > 0 {
        let len = try readCodeLengthLength(reader);
        clLengths(codeLengthOrder(i)) = len;
        if len != 0 {
            space = space - (32 >> len);
            nonZero = nonZero + 1;
        }
        i = i + 1;
    }
    if nonZero != 1 and space != 0 { return .Err(.InvalidPrefixCode) }
    let clCode = PrefixCode.build(clLengths);

    var symbol: Int64 = 0;
    var previous: Int64 = 8;
    var repeat: Int64 = 0;
    var repeatLength: Int64 = 0;
    var remaining: Int64 = 32768;
    while symbol < alphabetSize and remaining > 0 {
        let code = try clCode.decode(reader);
        if code < 16 {
            repeat = 0;
            lengths(symbol) = code;
            symbol = symbol + 1;
            if code != 0 {
                previous = code;
                remaining = remaining - (32768 >> code);
            }
            continue
        }
        // 16 repeats the previous non-zero length, 17 repeats zero; a run
        // of the same repeat code extends the previous run.
        let extraBits = if code == 16 { 2 } else { 3 };
        let newLength = if code == 16 { previous } else { 0 };
        if repeatLength != newLength {
            repeat = 0;
            repeatLength = newLength;
        }
        let oldRepeat = repeat;
        if repeat > 0 {
            repeat = (repeat - 2) << extraBits;
        }
        repeat = repeat + try reader.read(extraBits) + 3;
        let delta = repeat - oldRepeat;
        if symbol + delta > alphabetSize { return .Err(.InvalidPrefixCode) }
        for _ in 0..<delta {
            lengths(symbol) = repeatLength;
            symbol = symbol + 1;
        }
        if repeatLength != 0 {
            remaining = remaining - delta * (32768 >> repeatLength);
        }
    }
    if remaining != 0 { return .Err(.InvalidPrefixCode) }
    .Ok(PrefixCode.build(lengths))
}

/// One code-length code length, 0 to 5, in its fixed prefix code: read
/// 2 bits, and for 3 (binary 11) up to 2 more.
func readCodeLengthLength(mutating reader: BitReader) -> Result[Int64, BrotliError] {
    // The RFC's table, by the bits in the order they're read:
    // 00→0, 10→4, 01→3, 110→2, 1110→1, 1111→5. `read(2)` puts the first
    // bit lowest, so "10" reads as 1.
    let low = try reader.read(2);
    match low {
        0 => .Ok(0),
        2 => .Ok(3),
        1 => .Ok(4),
        _ => {
            if try reader.bit() == 0 { return .Ok(2) }
            if try reader.bit() == 0 { return .Ok(1) }
            .Ok(5)
        }
    }
}

/// A simple prefix code: 1 to 4 symbols with fixed lengths.
func readSimpleLengths(mutating reader: BitReader, alphabetSize: Int64, mutating lengths: Array[Int64]) -> Result[(), BrotliError] {
    let count = try reader.read(2) + 1;
    var bits: Int64 = 0;
    while (1 << bits) < alphabetSize { bits = bits + 1; }
    var symbols = Array[Int64]();
    for _ in 0..<count {
        let s = try reader.read(bits);
        if s >= alphabetSize { return .Err(.InvalidPrefixCode) }
        for t in symbols {
            if t == s { return .Err(.InvalidPrefixCode) }
        }
        symbols.append(s);
    }
    match count {
        1 => {
            lengths(symbols(0)) = 1;
        },
        2 => {
            lengths(symbols(0)) = 1;
            lengths(symbols(1)) = 1;
        },
        3 => {
            lengths(symbols(0)) = 1;
            lengths(symbols(1)) = 2;
            lengths(symbols(2)) = 2;
        },
        _ => {
            if try reader.bit() == 0 {
                for s in symbols { lengths(s) = 2; }
            } else {
                lengths(symbols(0)) = 1;
                lengths(symbols(1)) = 2;
                lengths(symbols(2)) = 3;
                lengths(symbols(3)) = 3;
            }
        }
    }
    .Ok(())
}
