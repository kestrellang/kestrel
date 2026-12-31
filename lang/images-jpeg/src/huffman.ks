module images.jpeg

// Huffman tables and the entropy-coded bit reader.

/// Codes up to this many bits decode with one table lookup.
let fastBits: Int64 = 9;

/// One DHT table, ready for decoding.
struct HuffmanTable {
    /// Indexed by the next `fastBits` bits: (length << 8) | symbol, or 0
    /// when the code is longer than `fastBits`.
    var fast: Array[Int64];
    /// For each code length 1...16, the largest code of that length (-1
    /// for none). Entry 17 is a sentinel that always matches.
    var maxCode: Array[Int64];
    /// For each length, what to add to a code to index `symbols`.
    var offset: Array[Int64];
    var symbols: Array[UInt8];
    /// False until a DHT segment defines this slot.
    var defined: Bool;

    init() {
        self.fast = [];
        self.maxCode = [];
        self.offset = [];
        self.symbols = [];
        self.defined = false;
    }

    /// Builds the canonical codes from the 16 per-length counts (JPEG
    /// Annex C). Fails if the counts describe more codes than fit.
    static func build(counts: Array[Int64], symbols: Array[UInt8]) -> HuffmanTable? {
        var table = HuffmanTable();
        table.fill(counts, symbols)
    }

    /// Fills in the lookup structures; `.None` if the counts are invalid.
    consuming func fill(counts: Array[Int64], symbols: Array[UInt8]) -> HuffmanTable? {
        self.fast = Array[Int64](repeating: 0, count: 1 << fastBits);
        self.maxCode = Array[Int64](repeating: -1, count: 18);
        self.offset = Array[Int64](repeating: 0, count: 18);
        self.symbols = symbols;
        self.defined = true;
        var code: Int64 = 0;
        var k: Int64 = 0;
        for length in 1..<17 {
            let n = counts(length - 1);
            self.offset(length) = k - code;
            if n > 0 {
                if code + n > (1 << length) { return .None; }
                for i in 0..<n {
                    if length <= fastBits {
                        // Every fastBits-bit pattern starting with this code.
                        let spread = fastBits - length;
                        let first = (code + i) << spread;
                        for j in 0..<(1 << spread) {
                            self.fast(first + j) = (length << 8) | Int64(from: symbols(k + i));
                        }
                    }
                }
                code = code + n;
                k = k + n;
                self.maxCode(length) = code - 1;
            }
            code = code << 1;
        }
        self.maxCode(17) = 0x7FFFFFFF;
        .Some(self)
    }
}

/// Reads entropy-coded bits, most significant first, from `data` between
/// `position` and `end`. Stuffed 0xFF00 pairs read as 0xFF; at a marker
/// or the end, zero bits are supplied (as libjpeg does) and `overran` set.
struct BitReader {
    let data: Array[UInt8];
    var position: Int64;
    let end: Int64;
    /// The low `count` bits are unread, oldest first.
    var buffer: Int64;
    var count: Int64;
    var overran: Bool;

    init(data data: Array[UInt8], position position: Int64, end end: Int64) {
        self.data = data;
        self.position = position;
        self.end = end;
        self.buffer = 0;
        self.count = 0;
        self.overran = false;
    }

    /// Tops the buffer up to at least 48 bits.
    mutating func fill() {
        while self.count <= 48 {
            var byte: Int64 = 0;
            if self.position < self.end {
                byte = Int64(from: self.data(self.position));
                if byte == 0xFF {
                    if self.position + 1 < self.end and self.data(self.position + 1) == 0 {
                        self.position = self.position + 2;
                    } else {
                        // A marker: stop here and feed zeros.
                        byte = 0;
                        self.overran = true;
                    }
                } else {
                    self.position = self.position + 1;
                }
            } else {
                self.overran = true;
            }
            self.buffer = (self.buffer << 8) | byte;
            self.count = self.count + 8;
        }
    }

    /// The next `n` bits (n ≤ 16) without consuming them.
    mutating func peek(n: Int64) -> Int64 {
        if self.count < n { self.fill(); }
        (self.buffer >> (self.count - n)) & ((1 << n) - 1)
    }

    mutating func consume(n: Int64) {
        self.count = self.count - n;
        self.buffer = self.buffer & ((1 << self.count) - 1);
    }

    mutating func bits(n: Int64) -> Int64 {
        if n == 0 { return 0; }
        let v = self.peek(n);
        self.consume(n);
        v
    }

    mutating func bit() -> Int64 { self.bits(1) }

    /// `n` bits as a signed value (JPEG's EXTEND).
    mutating func signed(n: Int64) -> Int64 {
        if n == 0 { return 0; }
        let v = self.bits(n);
        if v < (1 << (n - 1)) { return v - (1 << n) + 1; }
        v
    }

    /// The next Huffman-coded symbol, or -1 for a code no table entry has.
    mutating func decode(table: HuffmanTable) -> Int64 {
        let look = self.peek(16);
        let entry = table.fast(look >> (16 - fastBits));
        if entry != 0 {
            self.consume(entry >> 8);
            return entry & 0xFF;
        }
        var length = fastBits + 1;
        while length <= 16 {
            let code = look >> (16 - length);
            if code <= table.maxCode(length) {
                self.consume(length);
                return Int64(from: table.symbols(code + table.offset(length)));
            }
            length = length + 1;
        }
        // libjpeg warns and returns 0; corrupt either way.
        self.consume(16);
        -1
    }

    /// Drops the bits left in the current byte and steps over the RSTn
    /// marker that should follow. False if it isn't there.
    mutating func restart() -> Bool {
        // Bytes already pulled into the buffer were all before the marker.
        self.buffer = 0;
        self.count = 0;
        self.overran = false;
        if self.position + 1 >= self.end { return false; }
        let marker = self.data(self.position + 1);
        if self.data(self.position) != 0xFF or marker < 0xD0 or marker > 0xD7 { return false; }
        self.position = self.position + 2;
        true
    }
}
