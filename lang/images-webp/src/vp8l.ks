module images.webp

// VP8L, WebP's lossless format (RFC 9649 section 3): an ARGB image coded
// with LZ77 back-references, a color cache and up to five prefix codes per
// region, after up to four reversible transforms.

/// Reads bits least-significant first.
struct LosslessReader {
    let data: Array[UInt8];
    var position: Int64;
    let end: Int64;
    /// The low `count` bits are unread, oldest lowest.
    var buffer: Int64;
    var count: Int64;
    /// Zero bits appended past `end` (at the top of `buffer`).
    var padding: Int64;

    init(data data: Array[UInt8], position position: Int64, end end: Int64) {
        self.data = data;
        self.position = position;
        self.end = end;
        self.buffer = 0;
        self.count = 0;
        self.padding = 0;
    }

    /// True once a read has used bits past `end`.
    var overran: Bool { self.count < self.padding }

    mutating func fill() {
        while self.count <= 48 {
            var byte: Int64 = 0;
            if self.position < self.end {
                byte = Int64(from: self.data(self.position));
                self.position = self.position + 1;
            } else {
                self.padding = self.padding + 8;
            }
            self.buffer = self.buffer | (byte << self.count);
            self.count = self.count + 8;
        }
    }

    /// The next `n` bits (n ≤ 32) without consuming them.
    mutating func peek(n: Int64) -> Int64 {
        if self.count < n { self.fill(); }
        self.buffer & ((1 << n) - 1)
    }

    mutating func skip(n: Int64) {
        self.buffer = self.buffer >> n;
        self.count = self.count - n;
    }

    mutating func bits(n: Int64) -> Int64 {
        if n == 0 { return 0; }
        let v = self.peek(n);
        self.skip(n);
        v
    }
}

/// Codes up to this many bits decode with one lookup.
let tableBits: Int64 = 8;

/// A canonical prefix code, read as VP8L sends it (first code bit first).
struct PrefixCode {
    /// Indexed by the next `tableBits` bits: (length << 16) | symbol, or
    /// -1 when the code is longer.
    var table: Array[Int64];
    /// Canonical decoding for longer codes: per length, the first code and
    /// where its symbols start in `sorted`.
    var firstCode: Array[Int64];
    var firstIndex: Array[Int64];
    var counts: Array[Int64];
    var sorted: Array[Int64];
    /// The only symbol, for codes with one: it takes no bits.
    var single: Int64;

    /// Builds the code from per-symbol lengths. `.None` if the lengths
    /// don't form a complete code.
    static func build(lengths: Array[Int64]) -> PrefixCode? {
        var counts = Array[Int64](repeating: 0, count: 16);
        var used: Int64 = 0;
        var last: Int64 = 0;
        for s in 0..<lengths.count {
            if lengths(s) > 0 {
                counts(lengths(s)) = counts(lengths(s)) + 1;
                used = used + 1;
                last = s;
            }
        }
        var code = PrefixCode(table: [], firstCode: [], firstIndex: [], counts: counts, sorted: [], single: -1);
        if used == 0 { return .None; }
        if used == 1 {
            code.single = last;
            return .Some(code);
        }
        // Kraft sum must be exactly one.
        var left: Int64 = 1;
        for length in 1..<16 {
            left = left * 2 - counts(length);
            if left < 0 { return .None; }
        }
        if left != 0 { return .None; }
        var firstCode = Array[Int64](repeating: 0, count: 16);
        var firstIndex = Array[Int64](repeating: 0, count: 16);
        var next: Int64 = 0;
        var index: Int64 = 0;
        for length in 1..<16 {
            firstCode(length) = next;
            firstIndex(length) = index;
            next = (next + counts(length)) << 1;
            index = index + counts(length);
        }
        var sorted = Array[Int64](repeating: 0, count: used);
        var fill = firstIndex;
        var table = Array[Int64](repeating: -1, count: 1 << tableBits);
        for s in 0..<lengths.count {
            let length = lengths(s);
            if length == 0 { continue; }
            sorted(fill(length)) = s;
            let canonical = firstCode(length) + fill(length) - firstIndex(length);
            fill(length) = fill(length) + 1;
            if length > tableBits { continue; }
            // Stream order puts the code's first bit lowest.
            let reversed = reverseBits(canonical, length);
            var k = reversed;
            while k < (1 << tableBits) {
                table(k) = (length << 16) | s;
                k = k + (1 << length);
            }
        }
        code.table = table;
        code.firstCode = firstCode;
        code.firstIndex = firstIndex;
        code.sorted = sorted;
        .Some(code)
    }
}

func reverseBits(value: Int64, count: Int64) -> Int64 {
    var out: Int64 = 0;
    for i in 0..<count {
        out = (out << 1) | ((value >> i) & 1);
    }
    out
}

extend LosslessReader {
    mutating func read(code: PrefixCode) -> Int64 {
        if code.single >= 0 { return code.single; }
        let look = self.peek(15);
        let entry = code.table(look & ((1 << tableBits) - 1));
        if entry >= 0 {
            self.skip(entry >> 16);
            return entry & 0xFFFF;
        }
        // Longer than the table: walk the canonical code a bit at a time.
        var value: Int64 = 0;
        for length in 1..<16 {
            value = (value << 1) | ((look >> (length - 1)) & 1);
            let offset = value - code.firstCode(length);
            if offset >= 0 and offset < code.counts(length) {
                self.skip(length);
                return code.sorted(code.firstIndex(length) + offset);
            }
        }
        return -1;
    }
}

/// The order code-length code lengths are sent in.
let codeLengthOrder: Array[Int64] = [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];

/// The 120 short distance codes: (dx, dy) packed as dy * 16 + (8 - dx),
/// as in the spec's table.
let distanceMap: Array[Int64] = [
    0x18, 0x07, 0x17, 0x19, 0x28, 0x06, 0x27, 0x29, 0x16, 0x1a,
    0x26, 0x2a, 0x38, 0x05, 0x37, 0x39, 0x15, 0x1b, 0x36, 0x3a,
    0x25, 0x2b, 0x48, 0x04, 0x47, 0x49, 0x14, 0x1c, 0x35, 0x3b,
    0x46, 0x4a, 0x24, 0x2c, 0x58, 0x45, 0x4b, 0x34, 0x3c, 0x03,
    0x57, 0x59, 0x13, 0x1d, 0x56, 0x5a, 0x23, 0x2d, 0x44, 0x4c,
    0x55, 0x5b, 0x33, 0x3d, 0x68, 0x02, 0x67, 0x69, 0x12, 0x1e,
    0x66, 0x6a, 0x22, 0x2e, 0x54, 0x5c, 0x43, 0x4d, 0x65, 0x6b,
    0x32, 0x3e, 0x78, 0x01, 0x77, 0x79, 0x53, 0x5d, 0x11, 0x1f,
    0x64, 0x6c, 0x42, 0x4e, 0x76, 0x7a, 0x21, 0x2f, 0x75, 0x7b,
    0x31, 0x3f, 0x63, 0x6d, 0x52, 0x5e, 0x00, 0x74, 0x7c, 0x41,
    0x4f, 0x10, 0x20, 0x62, 0x6e, 0x30, 0x73, 0x7d, 0x51, 0x5f,
    0x40, 0x72, 0x7e, 0x61, 0x6f, 0x50, 0x71, 0x7f, 0x60, 0x70
];

/// One transform, as read; applied in reverse order.
struct Transform {
    /// 0 predictor, 1 color, 2 subtract green, 3 color indexing.
    let kind: Int64;
    /// Block size bits (predictor, color) or pixel packing bits (indexing).
    let bits: Int64;
    /// The image width the transform's output has.
    let width: Int64;
    /// The predictor/color sub-image, or the color table.
    let data: Array[UInt32];
}

/// Decodes a VP8L bitstream (after the 5-byte header is checked by the
/// caller) to ARGB pixels. Returns the pixels, or an error message.
func decodeLossless(data: Array[UInt8], start: Int64, end: Int64, width: Int64, height: Int64) -> Result[Array[UInt32], String] {
    var reader = LosslessReader(data: data, position: start, end: end);
    var transforms: [Transform] = [];
    var codedWidth = width;
    var seen: Int64 = 0;
    while reader.bits(1) == 1 {
        let kind = reader.bits(2);
        if (seen & (1 << kind)) != 0 { return .Err("a transform appears twice"); }
        seen = seen | (1 << kind);
        if kind == 0 or kind == 1 {
            let bits = reader.bits(3) + 2;
            let sub = try decodeImage(reader, divideRoundingUp(codedWidth, 1 << bits), divideRoundingUp(height, 1 << bits), false);
            transforms.append(Transform(kind: kind, bits: bits, width: codedWidth, data: sub));
        } else if kind == 2 {
            transforms.append(Transform(kind: kind, bits: 0, width: codedWidth, data: []));
        } else {
            let size = reader.bits(8) + 1;
            var table = try decodeImage(reader, size, 1, false);
            // The table is delta coded.
            for i in 1..<size { table(i) = addPixels(table(i), table(i - 1)); }
            var bits: Int64 = 0;
            if size <= 16 { bits = 1; }
            if size <= 4 { bits = 2; }
            if size <= 2 { bits = 3; }
            transforms.append(Transform(kind: kind, bits: bits, width: codedWidth, data: table));
            codedWidth = divideRoundingUp(codedWidth, 1 << bits);
        }
    }
    var pixels = try decodeImage(reader, codedWidth, height, true);
    if reader.overran { return .Err("data ended early"); }
    var i = transforms.count - 1;
    while i >= 0 {
        pixels = inverseTransform(transforms(i), pixels, height);
        i = i - 1;
    }
    .Ok(pixels)
}

func divideRoundingUp(a: Int64, b: Int64) -> Int64 { (a + b - 1) / b }

/// One entropy-coded image: the main image (`main`, which may have meta
/// prefix codes) or a transform's sub-image.
func decodeImage(mutating reader: LosslessReader, width: Int64, height: Int64, main: Bool) -> Result[Array[UInt32], String] {
    var cacheBits: Int64 = 0;
    if reader.bits(1) == 1 {
        cacheBits = reader.bits(4);
        if cacheBits < 1 or cacheBits > 11 { return .Err("bad color cache size"); }
    }
    var metaBits: Int64 = 0;
    var meta: Array[UInt32] = [];
    var metaWidth: Int64 = 1;
    var groups: Int64 = 1;
    if main and reader.bits(1) == 1 {
        metaBits = reader.bits(3) + 2;
        metaWidth = divideRoundingUp(width, 1 << metaBits);
        meta = try decodeImage(reader, metaWidth, divideRoundingUp(height, 1 << metaBits), false);
        for m in meta {
            let g = (Int64(from: m) >> 8) & 0xFFFF;
            if g + 1 > groups { groups = g + 1; }
        }
    }
    var cacheSize: Int64 = 0;
    if cacheBits > 0 { cacheSize = 1 << cacheBits; }
    // Five codes per group: green/length/cache, red, blue, alpha, distance.
    var codes: [PrefixCode] = [];
    for _ in 0..<groups {
        for k in 0..<5 {
            var alphabet: Int64 = 256;
            if k == 0 { alphabet = 256 + 24 + cacheSize; }
            if k == 4 { alphabet = 40; }
            codes.append(try readCode(reader, alphabet));
        }
    }
    let total = width * height;
    var pixels = Array[UInt32](repeating: 0, count: total);
    var cache = Array[UInt32](repeating: 0, count: cacheSize + 1);
    let cacheShift = 32 - cacheBits;
    var pos: Int64 = 0;
    // Pixels before `cached` are already in the color cache.
    var cached: Int64 = 0;
    while pos < total {
        var group: Int64 = 0;
        if metaBits > 0 {
            let x = pos % width;
            let y = pos / width;
            group = (Int64(from: meta((y >> metaBits) * metaWidth + (x >> metaBits))) >> 8) & 0xFFFF;
        }
        let base = group * 5;
        let green = reader.read(codes(base));
        if green < 0 { return .Err("bad prefix code"); }
        if green < 256 {
            let red = reader.read(codes(base + 1));
            let blue = reader.read(codes(base + 2));
            let alpha = reader.read(codes(base + 3));
            if red < 0 or blue < 0 or alpha < 0 { return .Err("bad prefix code"); }
            pixels(pos) = UInt32(truncating: (alpha << 24) | (red << 16) | (green << 8) | blue);
            pos = pos + 1;
        } else if green < 256 + 24 {
            let length = prefixValue(reader, green - 256);
            let symbol = reader.read(codes(base + 4));
            if symbol < 0 { return .Err("bad prefix code"); }
            let code = prefixValue(reader, symbol);
            var distance = code - 120;
            if code <= 120 {
                let packed = distanceMap(code - 1);
                distance = (packed >> 4) * width + 8 - (packed & 15);
                if distance < 1 { distance = 1; }
            }
            if distance > pos or pos + length > total { return .Err("back-reference out of range"); }
            for _ in 0..<length {
                pixels(pos) = pixels(pos - distance);
                pos = pos + 1;
            }
        } else {
            let index = green - 280;
            if index >= cacheSize { return .Err("bad color cache index"); }
            // Bring the cache up to date before reading from it.
            while cached < pos {
                insertCache(cache, pixels(cached), cacheShift);
                cached = cached + 1;
            }
            pixels(pos) = cache(index);
            pos = pos + 1;
        }
        if cacheBits > 0 {
            while cached < pos {
                insertCache(cache, pixels(cached), cacheShift);
                cached = cached + 1;
            }
        }
        if reader.overran { return .Err("data ended early"); }
    }
    .Ok(pixels)
}

func insertCache(mutating cache: Array[UInt32], argb: UInt32, shift: Int64) {
    let hash = ((Int64(from: argb) * 0x1E35A7BD) & 0xFFFFFFFF) >> shift;
    cache(hash) = argb;
}

/// A length or distance from its prefix symbol and extra bits.
func prefixValue(mutating reader: LosslessReader, prefix: Int64) -> Int64 {
    if prefix < 4 { return prefix + 1; }
    let extra = (prefix - 2) >> 1;
    let offset = (2 + (prefix & 1)) << extra;
    offset + reader.bits(extra) + 1
}

/// Reads one prefix code over `alphabet` symbols, simple or normal.
func readCode(mutating reader: LosslessReader, alphabet: Int64) -> Result[PrefixCode, String] {
    var lengths = Array[Int64](repeating: 0, count: alphabet);
    if reader.bits(1) == 1 {
        let symbols = reader.bits(1) + 1;
        let wide = reader.bits(1);
        let s0 = reader.bits(1 + 7 * wide);
        if s0 >= alphabet { return .Err("bad simple code"); }
        lengths(s0) = 1;
        if symbols == 2 {
            let s1 = reader.bits(8);
            if s1 >= alphabet { return .Err("bad simple code"); }
            lengths(s1) = 1;
        }
        guard let .Some(code) = PrefixCode.build(lengths) else { return .Err("bad simple code"); }
        return .Ok(code);
    }
    var lengthLengths = Array[Int64](repeating: 0, count: 19);
    let count = reader.bits(4) + 4;
    for i in 0..<count { lengthLengths(codeLengthOrder(i)) = reader.bits(3); }
    guard let .Some(lengthCode) = PrefixCode.build(lengthLengths) else { return .Err("bad code-length code"); }
    var maxSymbol = alphabet;
    if reader.bits(1) == 1 {
        let n = 2 + 2 * reader.bits(3);
        maxSymbol = 2 + reader.bits(n);
        if maxSymbol > alphabet { return .Err("bad code length count"); }
    }
    var symbol: Int64 = 0;
    var previous: Int64 = 8;
    while symbol < alphabet {
        if maxSymbol == 0 { break; }
        maxSymbol = maxSymbol - 1;
        let length = reader.read(lengthCode);
        if length < 0 { return .Err("bad code length"); }
        if length < 16 {
            lengths(symbol) = length;
            symbol = symbol + 1;
            if length != 0 { previous = length; }
            continue;
        }
        var repeat: Int64 = 0;
        var value: Int64 = 0;
        if length == 16 {
            repeat = 3 + reader.bits(2);
            value = previous;
        } else if length == 17 {
            repeat = 3 + reader.bits(3);
        } else {
            repeat = 11 + reader.bits(7);
        }
        if symbol + repeat > alphabet { return .Err("code lengths overflow"); }
        for _ in 0..<repeat {
            lengths(symbol) = value;
            symbol = symbol + 1;
        }
    }
    guard let .Some(code) = PrefixCode.build(lengths) else { return .Err("bad prefix code"); }
    .Ok(code)
}

// ---------------------------------------------------------------------------
// Transforms. Pixels are ARGB in a UInt32; arithmetic is per channel, mod 256.
// ---------------------------------------------------------------------------

func addPixels(a: UInt32, b: UInt32) -> UInt32 {
    let x = Int64(from: a);
    let y = Int64(from: b);
    let ag = ((x & 0xFF00FF00) + (y & 0xFF00FF00)) & 0xFF00FF00;
    let rb = ((x & 0x00FF00FF) + (y & 0x00FF00FF)) & 0x00FF00FF;
    UInt32(truncating: ag | rb)
}

func channel(p: Int64, shift: Int64) -> Int64 { (p >> shift) & 0xFF }

func average2(a: Int64, b: Int64) -> Int64 {
    (((a ^ b) & 0xFEFEFEFE) >> 1) + (a & b)
}

func clampByte(v: Int64) -> Int64 {
    if v < 0 { return 0; }
    if v > 255 { return 255; }
    v
}

/// Predictor `mode` from left, top, top-right and top-left.
func predict(mode: Int64, l: Int64, t: Int64, tr: Int64, tl: Int64) -> Int64 {
    // 14 and 15 are unused; libwebp predicts black for them.
    if mode == 0 or mode > 13 { return 0xFF000000; }
    if mode == 1 { return l; }
    if mode == 2 { return t; }
    if mode == 3 { return tr; }
    if mode == 4 { return tl; }
    if mode == 5 { return average2(average2(l, tr), t); }
    if mode == 6 { return average2(l, tl); }
    if mode == 7 { return average2(l, t); }
    if mode == 8 { return average2(tl, t); }
    if mode == 9 { return average2(t, tr); }
    if mode == 10 { return average2(average2(l, tl), average2(t, tr)); }
    if mode == 11 {
        // Select: whichever of L and T is nearer the gradient estimate.
        var pl: Int64 = 0;
        var pt: Int64 = 0;
        for shift in [0, 8, 16, 24] {
            let estimate = channel(l, shift) + channel(t, shift) - channel(tl, shift);
            pl = pl + (estimate - channel(l, shift)).abs();
            pt = pt + (estimate - channel(t, shift)).abs();
        }
        if pl < pt { return l; }
        return t;
    }
    var out: Int64 = 0;
    for shift in [0, 8, 16, 24] {
        var v: Int64 = 0;
        if mode == 12 {
            v = clampByte(channel(l, shift) + channel(t, shift) - channel(tl, shift));
        } else {
            // 13: ClampAddSubtractHalf(average(L, T), TL), C division.
            let a = channel(average2(l, t), shift);
            v = clampByte(a + (a - channel(tl, shift)) / 2);
        }
        out = out | (v << shift);
    }
    out
}

/// `(int8)a * (int8)b >> 5`.
func colorDelta(a: Int64, b: Int64) -> Int64 {
    var x = a;
    var y = b;
    if x >= 128 { x = x - 256; }
    if y >= 128 { y = y - 256; }
    (x * y) >> 5
}

func inverseTransform(t: Transform, pixels: Array[UInt32], height: Int64) -> Array[UInt32] {
    let width = t.width;
    if t.kind == 2 {
        var out = pixels;
        for i in 0..<out.count {
            let p = Int64(from: out(i));
            let g = (p >> 8) & 0xFF;
            let r = (((p >> 16) & 0xFF) + g) & 0xFF;
            let b = ((p & 0xFF) + g) & 0xFF;
            out(i) = UInt32(truncating: (p & 0xFF00FF00) | (r << 16) | b);
        }
        return out;
    }
    if t.kind == 1 {
        var out = pixels;
        let blocksWide = divideRoundingUp(width, 1 << t.bits);
        for y in 0..<height {
            for x in 0..<width {
                let element = Int64(from: t.data((y >> t.bits) * blocksWide + (x >> t.bits)));
                let i = y * width + x;
                let p = Int64(from: out(i));
                let g = (p >> 8) & 0xFF;
                let r = (((p >> 16) & 0xFF) + colorDelta(element & 0xFF, g)) & 0xFF;
                let b = ((p & 0xFF) + colorDelta((element >> 8) & 0xFF, g) + colorDelta((element >> 16) & 0xFF, r)) & 0xFF;
                out(i) = UInt32(truncating: (p & 0xFF00FF00) | (r << 16) | b);
            }
        }
        return out;
    }
    if t.kind == 0 {
        var out = pixels;
        let blocksWide = divideRoundingUp(width, 1 << t.bits);
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x;
                var prediction: Int64 = 0;
                if y == 0 and x == 0 {
                    prediction = 0xFF000000;
                } else if y == 0 {
                    prediction = Int64(from: out(i - 1));
                } else if x == 0 {
                    prediction = Int64(from: out(i - width));
                } else {
                    let mode = (Int64(from: t.data((y >> t.bits) * blocksWide + (x >> t.bits))) >> 8) & 0xF;
                    // The rightmost column's top-right is the row's first pixel.
                    prediction = predict(mode, Int64(from: out(i - 1)), Int64(from: out(i - width)), Int64(from: out(i - width + 1)), Int64(from: out(i - width - 1)));
                }
                out(i) = addPixels(out(i), UInt32(truncating: prediction));
            }
        }
        return out;
    }
    // Color indexing: unpack indices from green, look them up.
    let packedWidth = divideRoundingUp(width, 1 << t.bits);
    let perPixel = 8 >> t.bits;
    let mask = (1 << perPixel) - 1;
    var out = Array[UInt32](repeating: 0, count: width * height);
    for y in 0..<height {
        for x in 0..<width {
            let packed = Int64(from: pixels(y * packedWidth + (x >> t.bits)));
            let shift = (x & ((1 << t.bits) - 1)) * perPixel;
            let index = ((packed >> 8) >> shift) & mask;
            if index < t.data.count { out(y * width + x) = t.data(index); }
        }
    }
    out
}
