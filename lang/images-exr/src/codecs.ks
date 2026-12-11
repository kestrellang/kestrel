module images.exr

import deflate.(Zlib)
import images.(ImageError)

// The OpenEXR compression schemes, each turning one chunk's stored bytes
// back into its uncompressed layout: for every line, every channel's
// samples on that line, little-endian. Ported from OpenEXRCore
// (internal_rle.c, internal_zip.c, internal_piz.c, internal_huf.c,
// internal_pxr24.c, internal_b44.c).

func exrError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "exr", message: message) }

/// One channel as the chunk codecs see it.
struct ExrChannel {
    let name: String;
    /// 0 UINT, 1 HALF, 2 FLOAT.
    let pixelType: Int64;
    let xSampling: Int64;
    let ySampling: Int64;
    let linear: Bool;

    var bytes: Int64 { if self.pixelType == 1 { 2 } else { 4 } }
}

/// A chunk's rectangle in absolute pixel coordinates.
struct ExrBlock {
    let x: Int64;
    let y: Int64;
    let width: Int64;
    let height: Int64;
}

/// How many multiples of `sampling` lie in [start, start + count).
func sampledCount(start: Int64, count: Int64, sampling: Int64) -> Int64 {
    if sampling == 1 { return count; }
    let first = floorDivide(start + sampling - 1, sampling);
    let last = floorDivide(start + count - 1, sampling);
    if last < first { return 0; }
    last - first + 1
}

func floorDivide(a: Int64, b: Int64) -> Int64 {
    let q = a / b;
    if (a % b != 0) and ((a < 0) != (b < 0)) { return q - 1; }
    q
}

func floorModulo(a: Int64, b: Int64) -> Int64 { a - floorDivide(a, b) * b }

/// The channel's samples across the block (nx) and down it (ny).
func channelSize(channel: ExrChannel, block: ExrBlock) -> (Int64, Int64) {
    (sampledCount(block.x, block.width, channel.xSampling), sampledCount(block.y, block.height, channel.ySampling))
}

/// Bytes of the block once uncompressed.
func blockBytes(channels: Array[ExrChannel], block: ExrBlock) -> Int64 {
    var total: Int64 = 0;
    for channel in channels {
        let size = channelSize(channel, block);
        total = total + size.0 * size.1 * channel.bytes;
    }
    total
}

/// Undoes ZIP and RLE's byte predictor and the split into even and odd bytes.
func reconstructAndInterleave(data: Array[UInt8]) -> Array[UInt8] {
    let n = data.count;
    var out = Array[UInt8](repeating: 0, count: n);
    if n == 0 { return out; }
    let half = (n + 1) / 2;
    let source = data.asUnsafeSlice().pointer;
    out.ensureUnique();
    let target = out.asUnsafeSlice().pointer;
    // The running sum of the first half fills the even bytes; it carries
    // on into the second half, which fills the odd ones.
    var previous = unsafe source.read();
    unsafe target.write(previous);
    for i in 1..<n {
        let value = UInt8(truncating: Int64(from: previous) + Int64(from: unsafe source.offset(by: i).read()) - 128);
        previous = value;
        var to = i * 2;
        if i >= half { to = (i - half) * 2 + 1; }
        unsafe target.offset(by: to).write(value);
    }
    out
}

/// The encoder's side: split into even and odd bytes, then store each
/// byte's difference from the one before, plus 128.
func deconstruct(data: Array[UInt8]) -> Array[UInt8] {
    let n = data.count;
    var t = Array[UInt8](repeating: 0, count: n);
    let half = (n + 1) / 2;
    for i in 0..<n {
        if i % 2 == 0 { t(i / 2) = data(i); } else { t(half + i / 2) = data(i); }
    }
    var out = t;
    for i in 1..<n { out(i) = UInt8(truncating: Int64(from: t(i)) - Int64(from: t(i - 1)) + 128); }
    out
}

func undoZip(data: Array[UInt8], start: Int64, end: Int64, expected: Int64) -> Result[Array[UInt8], ImageError] {
    let inflated = match Zlib.decompress(data(start..<end)) {
        .Ok(bytes) => bytes,
        .Err(_) => { return .Err(exrError("bad zlib data")); }
    };
    if inflated.count != expected { return .Err(exrError("ZIP chunk has \(inflated.count) bytes, expected \(expected)")); }
    .Ok(reconstructAndInterleave(inflated))
}

/// Signed run lengths: n >= 0 repeats the next byte n + 1 times, n < 0
/// copies -n bytes.
func undoRle(data: Array[UInt8], start: Int64, end: Int64, expected: Int64) -> Result[Array[UInt8], ImageError] {
    var out: [UInt8] = [];
    out.reserveCapacity(expected);
    var at = start;
    while at < end {
        var count = Int64(from: data(at));
        at = at + 1;
        if count >= 128 {
            count = 256 - count;
            if at + count > end or out.count + count > expected { return .Err(exrError("bad RLE run")); }
            for k in 0..<count { out.append(data(at + k)); }
            at = at + count;
        } else {
            if at >= end or out.count + count + 1 > expected { return .Err(exrError("bad RLE run")); }
            for _ in 0..<(count + 1) { out.append(data(at)); }
            at = at + 1;
        }
    }
    if out.count != expected { return .Err(exrError("RLE chunk is short")); }
    .Ok(reconstructAndInterleave(out))
}

func appendRle(mutating out: Array[UInt8], data: Array[UInt8]) {
    let n = data.count;
    var start: Int64 = 0;
    while start < n {
        var run: Int64 = 1;
        while start + run < n and run < 128 and data(start + run) == data(start) { run = run + 1; }
        if run >= 3 {
            out.append(UInt8(truncating: run - 1));
            out.append(data(start));
            start = start + run;
            continue;
        }
        // Literals until three equal bytes in a row.
        var count: Int64 = 1;
        while start + count < n and count < 127 {
            let i = start + count;
            if i + 2 < n and data(i) == data(i + 1) and data(i) == data(i + 2) { break; }
            count = count + 1;
        }
        out.append(UInt8(truncating: 256 - count));
        for k in 0..<count { out.append(data(start + k)); }
        start = start + count;
    }
}

func readUInt32(data: Array[UInt8], at: Int64) -> Int64 {
    Int64(from: data(at)) | (Int64(from: data(at + 1)) << 8) | (Int64(from: data(at + 2)) << 16) | (Int64(from: data(at + 3)) << 24)
}

// MARK: PIZ

/// PIZ: a bitmap of which 16-bit values occur, Huffman-coded words, and a
/// 2D wavelet per channel (per 16-bit half of 32-bit samples).
func undoPiz(data: Array[UInt8], start: Int64, end: Int64, channels: Array[ExrChannel], block: ExrBlock, expected: Int64) -> Result[Array[UInt8], ImageError] {
    if start + 4 > end { return .Err(exrError("PIZ chunk is too short")); }
    let minNonZero = Int64(from: data(start)) | (Int64(from: data(start + 1)) << 8);
    let maxNonZero = Int64(from: data(start + 2)) | (Int64(from: data(start + 3)) << 8);
    var at = start + 4;
    if maxNonZero >= 8192 { return .Err(exrError("bad PIZ bitmap range")); }
    var bitmap = Array[UInt8](repeating: 0, count: 8192);
    if minNonZero <= maxNonZero {
        if at + maxNonZero - minNonZero + 1 > end { return .Err(exrError("PIZ bitmap ends early")); }
        for i in minNonZero..<(maxNonZero + 1) { bitmap(i) = data(at + i - minNonZero); }
        at = at + maxNonZero - minNonZero + 1;
    }
    // The values that occur, in order (0 always counts).
    var lut: [Int64] = [];
    for i in 0..<65536 {
        if i == 0 or ((Int64(from: bitmap(i >> 3)) >> (i & 7)) & 1) == 1 { lut.append(i); }
    }
    let maxValue = lut.count - 1;
    if at + 4 > end { return .Err(exrError("PIZ chunk ends early")); }
    let length = readUInt32(data, at);
    at = at + 4;
    if at + length > end { return .Err(exrError("PIZ Huffman data ends early")); }
    let words = expected / 2;
    var buffer = try huffmanDecode(data, at, length, words);

    var base: Int64 = 0;
    for channel in channels {
        let size = channelSize(channel, block);
        let count = channel.bytes / 2;
        for j in 0..<count { waveletDecode(buffer, base + j, size.0, count, size.1, count * size.0, maxValue); }
        base = base + size.0 * size.1 * count;
    }
    for i in 0..<words {
        let v = buffer(i);
        if v > maxValue { return .Err(exrError("PIZ value outside the bitmap")); }
        buffer(i) = lut(v);
    }
    .Ok(interleavePlanes(buffer, channels, block, expected))
}

/// Channel-by-channel planes of 16-bit words back into lines of channels.
func interleavePlanes(words: Array[Int64], channels: Array[ExrChannel], block: ExrBlock, expected: Int64) -> Array[UInt8] {
    var out: [UInt8] = [];
    out.reserveCapacity(expected);
    var starts: [Int64] = [];
    var base: Int64 = 0;
    for channel in channels {
        starts.append(base);
        let size = channelSize(channel, block);
        base = base + size.0 * size.1 * channel.bytes / 2;
    }
    var rows = Array[Int64](repeating: 0, count: channels.count);
    for y in block.y..<(block.y + block.height) {
        for c in 0..<channels.count {
            let channel = channels(c);
            if floorModulo(y, channel.ySampling) != 0 { continue; }
            let size = channelSize(channel, block);
            let rowWords = size.0 * channel.bytes / 2;
            let from = starts(c) + rows(c) * rowWords;
            for k in 0..<rowWords {
                let v = words(from + k);
                out.append(UInt8(truncating: v));
                out.append(UInt8(truncating: v >> 8));
            }
            rows(c) = rows(c) + 1;
        }
    }
    out
}

func signed16(v: Int64) -> Int64 {
    if v >= 32768 { return v - 65536; }
    v
}

/// The 14-bit wavelet's inverse (no modulo arithmetic).
func wdec14(l: Int64, h: Int64) -> (Int64, Int64) {
    let ls = signed16(l);
    let hs = signed16(h);
    let ai = ls + (hs & 1) + (hs >> 1);
    (ai & 65535, (ai - hs) & 65535)
}

/// The 16-bit wavelet's inverse (modulo 2^16).
func wdec16(l: Int64, h: Int64) -> (Int64, Int64) {
    let bb = (l - (h >> 1)) & 65535;
    let aa = (h + bb - 32768) & 65535;
    (aa, bb)
}

func waveletDecode(mutating buffer: Array[Int64], base: Int64, nx: Int64, ox: Int64, ny: Int64, oy: Int64, maxValue: Int64) {
    let w14 = maxValue < 16384;
    var n = nx;
    if ny < n { n = ny; }
    var p: Int64 = 1;
    while p <= n { p = p << 1; }
    p = p >> 1;
    var p2 = p;
    p = p >> 1;
    while p >= 1 {
        let oy1 = oy * p;
        let oy2 = oy * p2;
        let ox1 = ox * p;
        let ox2 = ox * p2;
        let ey = base + oy * (ny - p2);
        var py = base;
        while py <= ey {
            var px = py;
            let ex = py + ox * (nx - p2);
            while px <= ex {
                let p01 = px + ox1;
                let p10 = px + oy1;
                let p11 = p10 + ox1;
                if w14 {
                    let a = wdec14(buffer(px), buffer(p10));
                    let b = wdec14(buffer(p01), buffer(p11));
                    let top = wdec14(a.0, b.0);
                    let bottom = wdec14(a.1, b.1);
                    buffer(px) = top.0;
                    buffer(p01) = top.1;
                    buffer(p10) = bottom.0;
                    buffer(p11) = bottom.1;
                } else {
                    let a = wdec16(buffer(px), buffer(p10));
                    let b = wdec16(buffer(p01), buffer(p11));
                    let top = wdec16(a.0, b.0);
                    let bottom = wdec16(a.1, b.1);
                    buffer(px) = top.0;
                    buffer(p01) = top.1;
                    buffer(p10) = bottom.0;
                    buffer(p11) = bottom.1;
                }
                px = px + ox2;
            }
            // An odd column.
            if (nx & p) != 0 {
                let p10 = px + oy1;
                var pair = wdec16(buffer(px), buffer(p10));
                if w14 { pair = wdec14(buffer(px), buffer(p10)); }
                buffer(px) = pair.0;
                buffer(p10) = pair.1;
            }
            py = py + oy2;
        }
        // An odd line.
        if (ny & p) != 0 {
            var px = py;
            let ex = py + ox * (nx - p2);
            while px <= ex {
                let p01 = px + ox1;
                var pair = wdec16(buffer(px), buffer(p01));
                if w14 { pair = wdec14(buffer(px), buffer(p01)); }
                buffer(px) = pair.0;
                buffer(p01) = pair.1;
                px = px + ox2;
            }
        }
        p2 = p;
        p = p >> 1;
    }
}

/// Bits read most significant first.
struct BitReader {
    let data: Array[UInt8];
    var at: Int64;
    let end: Int64;
    var bits: Int64;
    var count: Int64;

    /// Adds a byte; false at the end of the input.
    mutating func fill() -> Bool {
        if self.at >= self.end { return false; }
        // Keep 54 bits so the shift can't lose any that are still needed.
        self.bits = ((self.bits & 18014398509481983) << 8) | Int64(from: self.data(self.at));
        self.at = self.at + 1;
        self.count = self.count + 8;
        true
    }

    mutating func read(n: Int64) -> Int64? {
        while self.count < n {
            if not self.fill() { return .None; }
        }
        self.count = self.count - n;
        .Some((self.bits >> self.count) & ((1 << n) - 1))
    }
}

let huffmanTableBits: Int64 = 14;

/// OpenEXR's Huffman coding of 16-bit words: a canonical code over symbols
/// 0..65536 whose lengths are sent with zero-run codes, and the largest
/// symbol meaning "repeat the last word n times".
func huffmanDecode(data: Array[UInt8], start: Int64, length: Int64, words: Int64) -> Result[Array[Int64], ImageError] {
    if length < 20 {
        if words != 0 { return .Err(exrError("PIZ Huffman data is too short")); }
        return .Ok([]);
    }
    let low = readUInt32(data, start);
    let high = readUInt32(data, start + 4);
    let bitCount = readUInt32(data, start + 12);
    if low > 65536 or high > 65536 or low > high { return .Err(exrError("bad Huffman symbol range")); }
    var reader = BitReader(data: data, at: start + 20, end: start + length, bits: 0, count: 0);

    // Code lengths, with 59..62 meaning short runs of zeros and 63 a long run.
    var lengths = Array[Int64](repeating: 0, count: 65537);
    var symbol = low;
    while symbol <= high {
        guard let .Some(l) = reader.read(6) else { return .Err(exrError("Huffman table ends early")); }
        if l == 63 {
            guard let .Some(extra) = reader.read(8) else { return .Err(exrError("Huffman table ends early")); }
            let run = extra + 6;
            if symbol + run > high + 1 { return .Err(exrError("Huffman zero run too long")); }
            symbol = symbol + run;
            continue;
        }
        if l >= 59 {
            let run = l - 59 + 2;
            if symbol + run > high + 1 { return .Err(exrError("Huffman zero run too long")); }
            symbol = symbol + run;
            continue;
        }
        lengths(symbol) = l;
        symbol = symbol + 1;
    }

    // Canonical codes: shorter codes are numerically higher.
    var firstCode = Array[Int64](repeating: 0, count: 59);
    for s in low..<(high + 1) { firstCode(lengths(s)) = firstCode(lengths(s)) + 1; }
    var next: Int64 = 0;
    var l: Int64 = 58;
    while l > 0 {
        let following = (next + firstCode(l)) >> 1;
        firstCode(l) = next;
        next = following;
        l = l - 1;
    }
    var codes = Array[Int64](repeating: 0, count: 65537);
    for s in low..<(high + 1) {
        let n = lengths(s);
        if n > 0 {
            codes(s) = firstCode(n);
            firstCode(n) = firstCode(n) + 1;
        }
    }

    // A table on the first 14 bits; longer codes are searched.
    let tableSize = 1 << huffmanTableBits;
    var tableLength = Array[Int64](repeating: 0, count: tableSize);
    var tableSymbol = Array[Int64](repeating: 0, count: tableSize);
    var longSymbols: [Int64] = [];
    for s in low..<(high + 1) {
        let n = lengths(s);
        if n == 0 { continue; }
        let code = codes(s);
        if (code >> n) != 0 { return .Err(exrError("bad Huffman code")); }
        if n > huffmanTableBits {
            let slot = code >> (n - huffmanTableBits);
            if tableLength(slot) != 0 { return .Err(exrError("Huffman codes overlap")); }
            tableSymbol(slot) = -1;
            longSymbols.append(s);
            continue;
        }
        let first = code << (huffmanTableBits - n);
        for i in 0..<(1 << (huffmanTableBits - n)) {
            if tableLength(first + i) != 0 or tableSymbol(first + i) == -1 { return .Err(exrError("Huffman codes overlap")); }
            tableLength(first + i) = n;
            tableSymbol(first + i) = s;
        }
    }

    // The coded bits start on the next whole byte.
    let byteCount = (bitCount + 7) / 8;
    let begin = reader.at;
    if begin + byteCount > start + length { return .Err(exrError("Huffman data ends early")); }
    var bits = BitReader(data: data, at: begin, end: begin + byteCount, bits: 0, count: 0);
    var out: [Int64] = [];
    out.reserveCapacity(words);
    let mask = tableSize - 1;
    let runCode = high;
    while bits.fill() {
        while bits.count >= huffmanTableBits {
            let slot = (bits.bits >> (bits.count - huffmanTableBits)) & mask;
            var found = -1;
            if tableLength(slot) != 0 {
                bits.count = bits.count - tableLength(slot);
                found = tableSymbol(slot);
            } else {
                if tableSymbol(slot) != -1 { return .Err(exrError("bad Huffman code")); }
                for s in longSymbols {
                    let n = lengths(s);
                    if (codes(s) >> (n - huffmanTableBits)) != slot { continue; }
                    while bits.count < n {
                        if not bits.fill() { break; }
                    }
                    if bits.count >= n and ((bits.bits >> (bits.count - n)) & ((1 << n) - 1)) == codes(s) {
                        bits.count = bits.count - n;
                        found = s;
                        break;
                    }
                }
                if found < 0 { return .Err(exrError("bad Huffman code")); }
            }
            try emitSymbol(found, runCode, bits, out, words);
        }
    }
    // The last few codes, from bits padded out to a byte.
    let padding = (8 - bitCount) & 7;
    bits.bits = bits.bits >> padding;
    bits.count = bits.count - padding;
    while bits.count > 0 {
        let slot = (bits.bits << (huffmanTableBits - bits.count)) & mask;
        if tableLength(slot) == 0 or tableLength(slot) > bits.count { return .Err(exrError("bad Huffman code at the end")); }
        bits.count = bits.count - tableLength(slot);
        try emitSymbol(tableSymbol(slot), runCode, bits, out, words);
    }
    if out.count != words { return .Err(exrError("Huffman data decodes to \(out.count) words, expected \(words)")); }
    .Ok(out)
}

func emitSymbol(symbol: Int64, runCode: Int64, mutating bits: BitReader, mutating out: Array[Int64], words: Int64) -> Result[(), ImageError] {
    if symbol != runCode {
        if out.count >= words { return .Err(exrError("Huffman data runs past the chunk")); }
        out.append(symbol);
        return .Ok(());
    }
    guard let .Some(repeat) = bits.read(8) else { return .Err(exrError("Huffman run ends early")); }
    if out.count == 0 or out.count + repeat > words { return .Err(exrError("bad Huffman run")); }
    let last = out(out.count - 1);
    for _ in 0..<repeat { out.append(last); }
    .Ok(())
}

// MARK: PXR24

/// PXR24: zlib over per-line byte planes of differences; floats keep their
/// top 24 bits.
func undoPxr24(data: Array[UInt8], start: Int64, end: Int64, channels: Array[ExrChannel], block: ExrBlock, expected: Int64) -> Result[Array[UInt8], ImageError] {
    let planes = match Zlib.decompress(data(start..<end)) {
        .Ok(bytes) => bytes,
        .Err(_) => { return .Err(exrError("bad zlib data")); }
    };
    var out: [UInt8] = [];
    out.reserveCapacity(expected);
    var at: Int64 = 0;
    for y in block.y..<(block.y + block.height) {
        for channel in channels {
            if floorModulo(y, channel.ySampling) != 0 { continue; }
            let w = channelSize(channel, block).0;
            var planeCount: Int64 = 4;
            if channel.pixelType == 1 { planeCount = 2; }
            if channel.pixelType == 2 { planeCount = 3; }
            if at + w * planeCount > planes.count { return .Err(exrError("PXR24 chunk ends early")); }
            var pixel: Int64 = 0;
            for x in 0..<w {
                var difference: Int64 = 0;
                for k in 0..<planeCount { difference = (difference << 8) | Int64(from: planes(at + k * w + x)); }
                if channel.pixelType == 2 { difference = difference << 8; }
                pixel = (pixel + difference) & 4294967295;
                out.append(UInt8(truncating: pixel));
                out.append(UInt8(truncating: pixel >> 8));
                if channel.pixelType != 1 {
                    out.append(UInt8(truncating: pixel >> 16));
                    out.append(UInt8(truncating: pixel >> 24));
                }
            }
            at = at + w * planeCount;
        }
    }
    .Ok(out)
}

// MARK: B44

/// B44 and B44A: half channels in 4x4 blocks of 14 bytes (or 3 for a flat
/// block); other channels stored as they are. Channel by channel, then
/// interleaved into lines.
func undoB44(data: Array[UInt8], start: Int64, end: Int64, channels: Array[ExrChannel], block: ExrBlock, expected: Int64) -> Result[Array[UInt8], ImageError] {
    var words = Array[Int64](repeating: 0, count: expected / 2);
    var base: Int64 = 0;
    var at = start;
    var s = Array[Int64](repeating: 0, count: 16);
    for channel in channels {
        let size = channelSize(channel, block);
        let nx = size.0;
        let ny = size.1;
        let count = nx * ny * channel.bytes / 2;
        if channel.pixelType != 1 {
            if at + count * 2 > end { return .Err(exrError("B44 chunk ends early")); }
            for i in 0..<count { words(base + i) = Int64(from: data(at + i * 2)) | (Int64(from: data(at + i * 2 + 1)) << 8); }
            at = at + count * 2;
            base = base + count;
            continue;
        }
        if channel.linear { return .Err(ImageError(kind: .unsupported, format: "exr", message: "B44 with perceptually linear (pLinear) channels")); }
        var y: Int64 = 0;
        while y < ny {
            var x: Int64 = 0;
            while x < nx {
                if at + 3 > end { return .Err(exrError("B44 chunk ends early")); }
                if data(at + 2) >= 52 {
                    unpack3(data, at, s);
                    at = at + 3;
                } else {
                    if at + 14 > end { return .Err(exrError("B44 chunk ends early")); }
                    unpack14(data, at, s);
                    at = at + 14;
                }
                for row in 0..<4 {
                    if y + row >= ny { break; }
                    for column in 0..<4 {
                        if x + column >= nx { break; }
                        words(base + (y + row) * nx + x + column) = s(row * 4 + column);
                    }
                }
                x = x + 4;
            }
            y = y + 4;
        }
        base = base + count;
    }
    .Ok(interleavePlanes(words, channels, block, expected))
}

/// Maps a stored ordered-magnitude value back to half bits.
func fromOrdered(v: Int64) -> Int64 {
    if (v & 32768) != 0 { return v & 32767; }
    (v ^ 65535) & 65535
}

func unpack3(data: Array[UInt8], at: Int64, mutating s: Array[Int64]) {
    let v = fromOrdered((Int64(from: data(at)) << 8) | Int64(from: data(at + 1)));
    for i in 0..<16 { s(i) = v; }
}

func unpack14(data: Array[UInt8], at: Int64, mutating s: Array[Int64]) {
    var b = Array[Int64](repeating: 0, count: 14);
    for i in 0..<14 { b(i) = Int64(from: data(at + i)); }
    s(0) = (b(0) << 8) | b(1);
    let shift = b(2) >> 2;
    let bias = 32 << shift;
    // Six-bit differences: down the first column, then along each row.
    s(4) = (s(0) + ((((b(2) << 4) | (b(3) >> 4)) & 63) << shift) - bias) & 65535;
    s(8) = (s(4) + ((((b(3) << 2) | (b(4) >> 6)) & 63) << shift) - bias) & 65535;
    s(12) = (s(8) + ((b(4) & 63) << shift) - bias) & 65535;
    s(1) = (s(0) + ((b(5) >> 2) << shift) - bias) & 65535;
    s(5) = (s(4) + ((((b(5) << 4) | (b(6) >> 4)) & 63) << shift) - bias) & 65535;
    s(9) = (s(8) + ((((b(6) << 2) | (b(7) >> 6)) & 63) << shift) - bias) & 65535;
    s(13) = (s(12) + ((b(7) & 63) << shift) - bias) & 65535;
    s(2) = (s(1) + ((b(8) >> 2) << shift) - bias) & 65535;
    s(6) = (s(5) + ((((b(8) << 4) | (b(9) >> 4)) & 63) << shift) - bias) & 65535;
    s(10) = (s(9) + ((((b(9) << 2) | (b(10) >> 6)) & 63) << shift) - bias) & 65535;
    s(14) = (s(13) + ((b(10) & 63) << shift) - bias) & 65535;
    s(3) = (s(2) + ((b(11) >> 2) << shift) - bias) & 65535;
    s(7) = (s(6) + ((((b(11) << 4) | (b(12) >> 4)) & 63) << shift) - bias) & 65535;
    s(11) = (s(10) + ((((b(12) << 2) | (b(13) >> 6)) & 63) << shift) - bias) & 65535;
    s(15) = (s(14) + ((b(13) & 63) << shift) - bias) & 65535;
    for i in 0..<16 { s(i) = fromOrdered(s(i)); }
}
