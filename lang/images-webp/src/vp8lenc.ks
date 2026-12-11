module images.webp

// The VP8L encoder. Images with at most 256 colors get a color-indexing
// transform (indices bundled 2, 4 or 8 to a pixel when the palette is
// small); others get subtract-green and a predictor transform with a mode
// chosen per 16×16 tile. The result is coded with LZ77 back-references
// (hash chains plus the pixel to the left and the one above), an optional
// color cache when it pays off, and one group of five prefix codes.

/// Writes bits least-significant first.
struct LosslessWriter {
    var out: Array[UInt8];
    var buffer: Int64;
    var count: Int64;

    init() {
        self.out = [];
        self.buffer = 0;
        self.count = 0;
    }

    /// The low `n` bits of `value` (n ≤ 32).
    mutating func put(value: Int64, n: Int64) {
        self.buffer = self.buffer | ((value & ((1 << n) - 1)) << self.count);
        self.count = self.count + n;
        while self.count >= 8 {
            self.out.append(UInt8(truncating: self.buffer));
            self.buffer = self.buffer >> 8;
            self.count = self.count - 8;
        }
    }

    consuming func finish() -> Array[UInt8] {
        if self.count > 0 { self.out.append(UInt8(truncating: self.buffer)); }
        self.out
    }
}

/// Encodes ARGB pixels as a VP8L bitstream, header included.
func encodeLossless(pixels: Array[UInt32], width: Int64, height: Int64) -> Array[UInt8] {
    var writer = LosslessWriter();
    writer.put(0x2F, 8);
    var alphaUsed: Int64 = 0;
    for p in pixels {
        if (Int64(from: p) >> 24) != 0xFF {
            alphaUsed = 1;
            break;
        }
    }
    writer.put(width - 1, 14);
    writer.put(height - 1, 14);
    writer.put(alphaUsed, 1);
    writer.put(0, 3);
    let palette = losslessPalette(pixels);
    if palette.count > 0 {
        let (packed, packedWidth) = indexPixels(writer, pixels, width, height, palette);
        writer.put(0, 1);
        writeEntropyImage(writer, packed, packedWidth, height, true);
        return writer.finish();
    }
    var residuals = pixels;
    subtractGreen(residuals);
    // Subtract green first, then the predictor, which the decoder undoes
    // in reverse.
    writer.put(1, 1);
    writer.put(2, 2);
    writer.put(1, 1);
    writer.put(0, 2);
    writer.put(predictorBits - 2, 3);
    let modes = choosePredictors(residuals, width, height);
    writeEntropyImage(writer, modes, divideRoundingUp(width, 1 << predictorBits), divideRoundingUp(height, 1 << predictorBits), false);
    residuals = predictResiduals(residuals, width, height, modes);
    writer.put(0, 1);
    writeEntropyImage(writer, residuals, width, height, true);
    writer.finish()
}

// ---------------------------------------------------------------------------
// Transforms
// ---------------------------------------------------------------------------

/// The image's colors sorted, when it has at most 256; otherwise empty.
func losslessPalette(pixels: Array[UInt32]) -> Array[UInt32] {
    let mask: Int64 = 1023;
    var keys = Array[Int64](repeating: -1, count: 1024);
    var colors: [UInt32] = [];
    var last: Int64 = -1;
    for p in pixels {
        let color = Int64(from: p);
        if color == last { continue; }
        last = color;
        var slot = ((color * 0x1E35A7BD) >> 10) & mask;
        while keys(slot) >= 0 and keys(slot) != color { slot = (slot + 1) & mask; }
        if keys(slot) == color { continue; }
        if colors.count == 256 { return []; }
        keys(slot) = color;
        colors.append(p);
    }
    colors.sorted(by: { a, b in a < b })
}

/// Writes the color-indexing transform and returns the indices packed into
/// green, with the packed width.
func indexPixels(mutating writer: LosslessWriter, pixels: Array[UInt32], width: Int64, height: Int64, palette: Array[UInt32]) -> (Array[UInt32], Int64) {
    writer.put(1, 1);
    writer.put(3, 2);
    writer.put(palette.count - 1, 8);
    // The table is sent delta coded.
    var deltas = palette;
    for i in 1..<palette.count { deltas(i) = subtractPixels(palette(i), palette(i - 1)); }
    writeEntropyImage(writer, deltas, palette.count, 1, false);
    var bits: Int64 = 0;
    if palette.count <= 16 { bits = 1; }
    if palette.count <= 4 { bits = 2; }
    if palette.count <= 2 { bits = 3; }
    let perPixel = 8 >> bits;
    let packedWidth = divideRoundingUp(width, 1 << bits);
    var packed = Array[UInt32](repeating: 0xFF000000, count: packedWidth * height);
    // Palette lookups by binary search.
    var lastColor: UInt32 = palette(0);
    var lastIndex: Int64 = 0;
    for y in 0..<height {
        for x in 0..<width {
            let color = pixels(y * width + x);
            if color != lastColor {
                lastColor = color;
                lastIndex = paletteIndex(palette, color);
            }
            let at = y * packedWidth + (x >> bits);
            let shift = 8 + (x & ((1 << bits) - 1)) * perPixel;
            packed(at) = UInt32(truncating: Int64(from: packed(at)) | (lastIndex << shift));
        }
    }
    (packed, packedWidth)
}

func paletteIndex(palette: Array[UInt32], color: UInt32) -> Int64 {
    var low: Int64 = 0;
    var high = palette.count - 1;
    while low < high {
        let middle = (low + high) / 2;
        if palette(middle) < color { low = middle + 1; } else { high = middle; }
    }
    low
}

func subtractPixels(a: UInt32, b: UInt32) -> UInt32 {
    let x = Int64(from: a);
    let y = Int64(from: b);
    let ag = ((x | 0x00FF00FF) - (y & 0xFF00FF00)) & 0xFF00FF00;
    let rb = ((x | 0xFF00FF00) - (y & 0x00FF00FF)) & 0x00FF00FF;
    UInt32(truncating: ag | rb)
}

func subtractGreen(mutating pixels: Array[UInt32]) {
    for i in 0..<pixels.count {
        let p = Int64(from: pixels(i));
        let g = (p >> 8) & 0xFF;
        let r = (((p >> 16) & 0xFF) - g) & 0xFF;
        let b = ((p & 0xFF) - g) & 0xFF;
        pixels(i) = UInt32(truncating: (p & 0xFF00FF00) | (r << 16) | b);
    }
}

/// Predictor tiles are 2^4 = 16 pixels on a side.
let predictorBits: Int64 = 4;

/// The prediction for pixel (x, y) under `mode`, with the decoder's rules
/// for the first row and column.
func predictionAt(pixels: Array[UInt32], width: Int64, x: Int64, y: Int64, mode: Int64) -> Int64 {
    let i = y * width + x;
    if y == 0 {
        if x == 0 { return 0xFF000000; }
        return Int64(from: pixels(i - 1));
    }
    if x == 0 { return Int64(from: pixels(i - width)); }
    predict(mode, Int64(from: pixels(i - 1)), Int64(from: pixels(i - width)), Int64(from: pixels(i - width + 1)), Int64(from: pixels(i - width - 1)))
}

/// How costly a residual byte is, roughly its distance from zero.
func residualCost(residual: Int64) -> Int64 {
    byteCost(residual & 0xFF) + byteCost((residual >> 8) & 0xFF) + byteCost((residual >> 16) & 0xFF) + byteCost((residual >> 24) & 0xFF)
}

func byteCost(v: Int64) -> Int64 {
    if v < 128 { return v; }
    256 - v
}

/// For each tile, the predictor mode (0 to 13) whose residuals are
/// smallest, stored in green as the transform's sub-image expects.
func choosePredictors(pixels: Array[UInt32], width: Int64, height: Int64) -> Array[UInt32] {
    let tilesWide = divideRoundingUp(width, 1 << predictorBits);
    let tilesHigh = divideRoundingUp(height, 1 << predictorBits);
    var modes = Array[UInt32](repeating: 0, count: tilesWide * tilesHigh);
    for ty in 0..<tilesHigh {
        for tx in 0..<tilesWide {
            let x0 = tx << predictorBits;
            let y0 = ty << predictorBits;
            var x1 = x0 + (1 << predictorBits);
            var y1 = y0 + (1 << predictorBits);
            if x1 > width { x1 = width; }
            if y1 > height { y1 = height; }
            var best: Int64 = 0;
            var bestCost: Int64 = -1;
            for mode in 0..<14 {
                var cost: Int64 = 0;
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let prediction = predictionAt(pixels, width, x, y, mode);
                        cost = cost + residualCost(Int64(from: subtractPixels(pixels(y * width + x), UInt32(truncating: prediction))));
                    }
                    if bestCost >= 0 and cost >= bestCost { break; }
                }
                if bestCost < 0 or cost < bestCost {
                    bestCost = cost;
                    best = mode;
                }
            }
            modes(ty * tilesWide + tx) = UInt32(truncating: 0xFF000000 | (best << 8));
        }
    }
    modes
}

func predictResiduals(pixels: Array[UInt32], width: Int64, height: Int64, modes: Array[UInt32]) -> Array[UInt32] {
    let tilesWide = divideRoundingUp(width, 1 << predictorBits);
    var out = pixels;
    for y in 0..<height {
        for x in 0..<width {
            let mode = (Int64(from: modes((y >> predictorBits) * tilesWide + (x >> predictorBits))) >> 8) & 0xF;
            let prediction = predictionAt(pixels, width, x, y, mode);
            out(y * width + x) = subtractPixels(pixels(y * width + x), UInt32(truncating: prediction));
        }
    }
    out
}

// ---------------------------------------------------------------------------
// LZ77 and the color cache
// ---------------------------------------------------------------------------

/// A literal pixel (`length` 0), a color-cache hit (`length` -1, `value`
/// the index) or a copy of `length` pixels from `value` pixels back.
struct Token {
    let length: Int64;
    let value: Int64;
}

let maxCopyLength: Int64 = 4096;
let maxCopyDistance: Int64 = (1 << 20) - 120;
let hashBits: Int64 = 16;
let chainLimit: Int64 = 8;
/// A match this long ends the search.
let goodLength: Int64 = 64;

func pixelHash(pixels: Array[UInt32], i: Int64) -> Int64 {
    let key = (Int64(from: pixels(i)) * 0x1E35A7BD + Int64(from: pixels(i + 1)) * 0x5BD1E995) & 0xFFFFFFFF;
    key >> (32 - hashBits)
}

/// How many pixels from `at` repeat those from `from`, up to `limit`
/// (which the caller keeps inside the array).
func matchLength(pixels: Array[UInt32], at: Int64, from: Int64, limit: Int64) -> Int64 {
    let base = pixels.asUnsafeSlice().pointer;
    let a = base.offset(by: at);
    let b = base.offset(by: from);
    var n: Int64 = 0;
    while n < limit and unsafe (a.offset(by: n).read() == b.offset(by: n).read()) { n = n + 1; }
    n
}

/// Greedy LZ77: at each pixel, the longest match among the pixel to the
/// left, the one above and the hash chain, if it's at least 3 long.
func findCopies(pixels: Array[UInt32], width: Int64) -> Array[Token] {
    let total = pixels.count;
    var head = Array[Int64](repeating: -1, count: 1 << hashBits);
    var previous = Array[Int64](repeating: -1, count: total);
    var tokens: [Token] = [];
    var i: Int64 = 0;
    while i < total {
        var limit = total - i;
        if limit > maxCopyLength { limit = maxCopyLength; }
        var bestLength: Int64 = 0;
        var bestDistance: Int64 = 0;
        if i >= 1 {
            bestLength = matchLength(pixels, i, i - 1, limit);
            bestDistance = 1;
        }
        if i >= width {
            let n = matchLength(pixels, i, i - width, limit);
            if n > bestLength {
                bestLength = n;
                bestDistance = width;
            }
        }
        if i + 1 < total and bestLength < goodLength and bestLength < limit {
            var candidate = head(pixelHash(pixels, i));
            var steps: Int64 = 0;
            while candidate >= 0 and steps < chainLimit and i - candidate <= maxCopyDistance {
                if pixels(candidate + bestLength) == pixels(i + bestLength) or bestLength == 0 {
                    let n = matchLength(pixels, i, candidate, limit);
                    if n > bestLength {
                        bestLength = n;
                        bestDistance = i - candidate;
                        if n >= goodLength or n == limit { break; }
                    }
                }
                candidate = previous(candidate);
                steps = steps + 1;
            }
        }
        var advance: Int64 = 1;
        if bestLength >= 3 {
            tokens.append(Token(length: bestLength, value: bestDistance));
            advance = bestLength;
        } else {
            tokens.append(Token(length: 0, value: Int64(from: pixels(i))));
        }
        for k in i..<(i + advance) {
            if k + 1 >= total { break; }
            let h = pixelHash(pixels, k);
            previous(k) = head(h);
            head(h) = k;
        }
        i = i + advance;
    }
    tokens
}

/// Replaces literals already in a color cache of 2^`bits` entries with
/// cache hits.
func applyCache(tokens: Array[Token], pixels: Array[UInt32], bits: Int64) -> Array[Token] {
    var cache = Array[Int64](repeating: -1, count: 1 << bits);
    let shift = 32 - bits;
    var out: [Token] = [];
    out.reserveCapacity(tokens.count);
    var pos: Int64 = 0;
    for token in tokens {
        if token.length > 0 {
            out.append(token);
            for k in pos..<(pos + token.length) {
                let p = Int64(from: pixels(k));
                cache(((p * 0x1E35A7BD) & 0xFFFFFFFF) >> shift) = p;
            }
            pos = pos + token.length;
            continue;
        }
        let p = token.value;
        let index = ((p * 0x1E35A7BD) & 0xFFFFFFFF) >> shift;
        if cache(index) == p {
            out.append(Token(length: -1, value: index));
        } else {
            out.append(token);
            cache(index) = p;
        }
        pos = pos + 1;
    }
    out
}

// ---------------------------------------------------------------------------
// Prefix codes
// ---------------------------------------------------------------------------

/// A length or distance's prefix symbol, extra bit count and extra bits.
func prefixEncode(value: Int64) -> (Int64, Int64, Int64) {
    let x = value - 1;
    if x < 4 { return (x, 0, 0); }
    var high: Int64 = 0;
    while (x >> (high + 1)) != 0 { high = high + 1; }
    let second = (x >> (high - 1)) & 1;
    (2 * high + second, high - 1, x & ((1 << (high - 1)) - 1))
}

/// Distance codes 1 to 120 name nearby (dx, dy) offsets; larger codes are
/// the distance plus 120. Returns the code for `distance` in an image
/// `width` wide.
func distanceCode(distance: Int64, width: Int64, nearby: Array[Int64]) -> Int64 {
    if distance < nearby.count and nearby(distance) > 0 { return nearby(distance); }
    distance + 120
}

/// The smallest short code for each distance a short code reaches.
func nearbyCodes(width: Int64) -> Array[Int64] {
    var out = Array[Int64](repeating: 0, count: 7 * width + 9);
    var code: Int64 = 120;
    while code >= 1 {
        let packed = distanceMap(code - 1);
        var distance = (packed >> 4) * width + 8 - (packed & 15);
        if distance < 1 { distance = 1; }
        if distance < out.count { out(distance) = code; }
        code = code - 1;
    }
    out
}

/// Per-symbol code lengths no longer than `limit`, from symbol counts.
/// Unused symbols get 0; a single used symbol gets 1 (sent, but read as
/// taking no bits).
func codeLengths(counts: Array[Int64], limit: Int64) -> Array[Int64] {
    var lengths = Array[Int64](repeating: 0, count: counts.count);
    var used: [Int64] = [];
    for s in 0..<counts.count {
        if counts(s) > 0 { used.append(s); }
    }
    if used.count == 0 { return lengths; }
    if used.count == 1 {
        lengths(used(0)) = 1;
        return lengths;
    }
    // Raise the smallest counts until the tree fits in `limit` bits.
    var floor: Int64 = 1;
    loop {
        var weights: [Int64] = [];
        for s in used {
            var w = counts(s);
            if w < floor { w = floor; }
            weights.append(w);
        }
        let depths = huffmanDepths(weights);
        var deepest: Int64 = 0;
        for d in depths {
            if d > deepest { deepest = d; }
        }
        if deepest <= limit {
            for k in 0..<used.count { lengths(used(k)) = depths(k); }
            return lengths;
        }
        floor = floor * 2;
    }
}

/// Huffman code depths for `weights` (at least 2), by the two-queue method.
func huffmanDepths(weights: Array[Int64]) -> Array[Int64] {
    let n = weights.count;
    var order: [Int64] = [];
    for i in 0..<n { order.append(i); }
    order = order.sorted(by: { a, b in weights(a) < weights(b) or (weights(a) == weights(b) and a < b) });
    // Nodes 0..<n are leaves in sorted order, then internal nodes.
    var weight = Array[Int64](repeating: 0, count: 2 * n);
    var parent = Array[Int64](repeating: -1, count: 2 * n);
    for i in 0..<n { weight(i) = weights(order(i)); }
    var leaf: Int64 = 0;
    var inner = n;
    var made = n;
    while made < 2 * n - 1 {
        var pick = [0, 0];
        for k in 0..<2 {
            if leaf < n and (inner >= made or weight(leaf) <= weight(inner)) {
                pick(k) = leaf;
                leaf = leaf + 1;
            } else {
                pick(k) = inner;
                inner = inner + 1;
            }
        }
        weight(made) = weight(pick(0)) + weight(pick(1));
        parent(pick(0)) = made;
        parent(pick(1)) = made;
        made = made + 1;
    }
    var depth = Array[Int64](repeating: 0, count: 2 * n);
    var node = 2 * n - 3;
    while node >= 0 {
        depth(node) = depth(parent(node)) + 1;
        node = node - 1;
    }
    var out = Array[Int64](repeating: 0, count: n);
    for i in 0..<n { out(order(i)) = depth(i); }
    out
}

/// Canonical codes from lengths, bit-reversed for LSB-first writing. A
/// code with one symbol writes nothing.
struct PrefixWriter {
    var codes: Array[Int64];
    var lengths: Array[Int64];

    init(lengths lengths: Array[Int64]) {
        var used: Int64 = 0;
        var counts = Array[Int64](repeating: 0, count: 16);
        for l in lengths {
            if l > 0 {
                counts(l) = counts(l) + 1;
                used = used + 1;
            }
        }
        var next = Array[Int64](repeating: 0, count: 16);
        var code: Int64 = 0;
        for l in 1..<16 {
            next(l) = code;
            code = (code + counts(l)) << 1;
        }
        var codes = Array[Int64](repeating: 0, count: lengths.count);
        var effective = lengths;
        for s in 0..<lengths.count {
            let l = lengths(s);
            if l == 0 { continue; }
            codes(s) = reverseBits(next(l), l);
            next(l) = next(l) + 1;
            if used == 1 { effective(s) = 0; }
        }
        self.codes = codes;
        self.lengths = effective;
    }

    func write(mutating writer: LosslessWriter, symbol: Int64) {
        let l = self.lengths(symbol);
        if l > 0 { writer.put(self.codes(symbol), l); }
    }
}

/// Sends a prefix code's lengths: as a simple code when it has at most
/// two symbols below 256, otherwise run-length coded through a
/// code-length code.
func writeCodeLengths(mutating writer: LosslessWriter, lengths: Array[Int64]) {
    var used: [Int64] = [];
    for s in 0..<lengths.count {
        if lengths(s) > 0 { used.append(s); }
    }
    if used.count <= 2 {
        var small = true;
        for s in used {
            if s >= 256 { small = false; }
        }
        if small {
            writer.put(1, 1);
            if used.count == 0 {
                // No symbol is ever read; send symbol 0 alone.
                writer.put(0, 1);
                writer.put(0, 1);
                writer.put(0, 1);
                return;
            }
            writer.put(used.count - 1, 1);
            if used(0) <= 1 {
                writer.put(0, 1);
                writer.put(used(0), 1);
            } else {
                writer.put(1, 1);
                writer.put(used(0), 8);
            }
            if used.count == 2 { writer.put(used(1), 8); }
            return;
        }
    }
    writer.put(0, 1);
    // Tokens: 0-15 literal lengths, 16 repeat previous (3-6), 17 zeros
    // (3-10), 18 zeros (11-138), each with its extra bits.
    var symbols: [Int64] = [];
    var extras: [Int64] = [];
    var i: Int64 = 0;
    while i < lengths.count {
        let value = lengths(i);
        var run: Int64 = 1;
        while i + run < lengths.count and lengths(i + run) == value { run = run + 1; }
        i = i + run;
        if value == 0 {
            while run >= 11 {
                var n = run;
                if n > 138 { n = 138; }
                symbols.append(18);
                extras.append(n - 11);
                run = run - n;
            }
            if run >= 3 {
                symbols.append(17);
                extras.append(run - 3);
                run = 0;
            }
            for _ in 0..<run {
                symbols.append(0);
                extras.append(0);
            }
            continue;
        }
        symbols.append(value);
        extras.append(0);
        run = run - 1;
        while run >= 3 {
            var n = run;
            if n > 6 { n = 6; }
            symbols.append(16);
            extras.append(n - 3);
            run = run - n;
        }
        for _ in 0..<run {
            symbols.append(value);
            extras.append(0);
        }
    }
    var counts = Array[Int64](repeating: 0, count: 19);
    for s in symbols { counts(s) = counts(s) + 1; }
    let lengthLengths = codeLengths(counts, 7);
    var sent: Int64 = 19;
    while sent > 4 and lengthLengths(codeLengthOrder(sent - 1)) == 0 { sent = sent - 1; }
    writer.put(sent - 4, 4);
    for k in 0..<sent { writer.put(lengthLengths(codeLengthOrder(k)), 3); }
    // Every length is sent (no max_symbol).
    writer.put(0, 1);
    let lengthCode = PrefixWriter(lengths: lengthLengths);
    for k in 0..<symbols.count {
        lengthCode.write(writer, symbols(k));
        let s = symbols(k);
        if s == 16 { writer.put(extras(k), 2); }
        if s == 17 { writer.put(extras(k), 3); }
        if s == 18 { writer.put(extras(k), 7); }
    }
}

/// Symbol counts for the five codes, and the estimated size in bits.
struct Histograms {
    var green: Array[Int64];
    var red: Array[Int64];
    var blue: Array[Int64];
    var alpha: Array[Int64];
    var distance: Array[Int64];
    var extraBits: Int64;

    init(tokens: Array[Token], cacheBits: Int64, width: Int64, nearby: Array[Int64]) {
        var cacheSize: Int64 = 0;
        if cacheBits > 0 { cacheSize = 1 << cacheBits; }
        self.green = Array[Int64](repeating: 0, count: 256 + 24 + cacheSize);
        self.red = Array[Int64](repeating: 0, count: 256);
        self.blue = Array[Int64](repeating: 0, count: 256);
        self.alpha = Array[Int64](repeating: 0, count: 256);
        self.distance = Array[Int64](repeating: 0, count: 40);
        self.extraBits = 0;
        for token in tokens {
            if token.length == 0 {
                let p = token.value;
                self.green((p >> 8) & 0xFF) = self.green((p >> 8) & 0xFF) + 1;
                self.red((p >> 16) & 0xFF) = self.red((p >> 16) & 0xFF) + 1;
                self.blue(p & 0xFF) = self.blue(p & 0xFF) + 1;
                self.alpha((p >> 24) & 0xFF) = self.alpha((p >> 24) & 0xFF) + 1;
                continue;
            }
            if token.length < 0 {
                self.green(280 + token.value) = self.green(280 + token.value) + 1;
                continue;
            }
            let (lengthSymbol, lengthExtra, _) = prefixEncode(token.length);
            self.green(256 + lengthSymbol) = self.green(256 + lengthSymbol) + 1;
            let (distanceSymbol, distanceExtra, _) = prefixEncode(distanceCode(token.value, width, nearby));
            self.distance(distanceSymbol) = self.distance(distanceSymbol) + 1;
            self.extraBits = self.extraBits + lengthExtra + distanceExtra;
        }
    }

    /// Bits to code everything with ideal (entropy) codes.
    var estimate: Float64 {
        Float64(rounding: self.extraBits) + entropyBits(self.green) + entropyBits(self.red) + entropyBits(self.blue) + entropyBits(self.alpha) + entropyBits(self.distance)
    }
}

func entropyBits(counts: Array[Int64]) -> Float64 {
    var total: Int64 = 0;
    for c in counts { total = total + c; }
    if total == 0 { return 0.0; }
    let t = Float64(rounding: total);
    var bits = 0.0;
    for c in counts {
        if c == 0 { continue; }
        let n = Float64(rounding: c);
        bits = bits - n * (n / t).log2();
    }
    bits
}

/// Codes one image: the color cache choice, (for the main image) no meta
/// prefix codes, five prefix codes, then the tokens.
func writeEntropyImage(mutating writer: LosslessWriter, pixels: Array[UInt32], width: Int64, height: Int64, main: Bool) {
    let nearby = nearbyCodes(width);
    var tokens = findCopies(pixels, width);
    var histograms = Histograms(tokens, 0, width, nearby);
    var cacheBits: Int64 = 0;
    // Try a few cache sizes and keep the one with the smallest estimate.
    var best = histograms.estimate;
    for bits in [4, 7, 10] {
        let cached = applyCache(tokens, pixels, bits);
        let trial = Histograms(cached, bits, width, nearby);
        // The bigger green alphabet costs about a bit per entry to send.
        let estimate = trial.estimate + Float64(rounding: 1 << bits);
        if estimate < best {
            best = estimate;
            cacheBits = bits;
        }
    }
    if cacheBits > 0 {
        tokens = applyCache(tokens, pixels, cacheBits);
        histograms = Histograms(tokens, cacheBits, width, nearby);
        writer.put(1, 1);
        writer.put(cacheBits, 4);
    } else {
        writer.put(0, 1);
    }
    if main { writer.put(0, 1); }
    let greenLengths = codeLengths(histograms.green, 15);
    let redLengths = codeLengths(histograms.red, 15);
    let blueLengths = codeLengths(histograms.blue, 15);
    let alphaLengths = codeLengths(histograms.alpha, 15);
    let distanceLengths = codeLengths(histograms.distance, 15);
    writeCodeLengths(writer, greenLengths);
    writeCodeLengths(writer, redLengths);
    writeCodeLengths(writer, blueLengths);
    writeCodeLengths(writer, alphaLengths);
    writeCodeLengths(writer, distanceLengths);
    let green = PrefixWriter(lengths: greenLengths);
    let red = PrefixWriter(lengths: redLengths);
    let blue = PrefixWriter(lengths: blueLengths);
    let alpha = PrefixWriter(lengths: alphaLengths);
    let distance = PrefixWriter(lengths: distanceLengths);
    for token in tokens {
        if token.length == 0 {
            let p = token.value;
            green.write(writer, (p >> 8) & 0xFF);
            red.write(writer, (p >> 16) & 0xFF);
            blue.write(writer, p & 0xFF);
            alpha.write(writer, (p >> 24) & 0xFF);
            continue;
        }
        if token.length < 0 {
            green.write(writer, 280 + token.value);
            continue;
        }
        let (lengthSymbol, lengthExtra, lengthBits) = prefixEncode(token.length);
        green.write(writer, 256 + lengthSymbol);
        writer.put(lengthBits, lengthExtra);
        let (distanceSymbol, distanceExtra, distanceBits) = prefixEncode(distanceCode(token.value, width, nearby));
        distance.write(writer, distanceSymbol);
        writer.put(distanceBits, distanceExtra);
    }
}
