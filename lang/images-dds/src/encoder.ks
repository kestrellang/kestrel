module images.dds

import images.(RawImage, PixelLayout)

// Writes a legacy DDS header (no DX10 extension, which older readers lack)
// and one surface without mipmaps: BGRA/BGR/luminance, or BC1/BC3/BC4/BC5
// blocks. Block encoders fit endpoints along the colours' principal axis,
// refine them by least squares, then pick each pixel's nearest palette
// entry using the decoder's own palette.

func appendUInt32(mutating out: Array[UInt8], value: Int64) {
    for k in 0..<4 { out.append(UInt8(truncating: value >> (k * 8))); }
}

func encodeDds(image: RawImage, compression: DdsCompression) -> Array[UInt8] {
    let width = image.width;
    let height = image.height;
    let blocks = ((width + 3) / 4) * ((height + 3) / 4);
    let layout = image.layout;
    let channels = layout.channels.count;
    // Pixel format: flags, FourCC, bit count and R/G/B/A masks.
    var pfFlags: Int64 = 4;
    var fourCode: Int64 = 0;
    var bits: Int64 = 0;
    var masks: [Int64] = [0, 0, 0, 0];
    var pitch: Int64 = 0;
    match compression {
        .none => {
            pitch = width * channels;
            bits = channels * 8;
            if channels < 3 {
                pfFlags = 0x20000;
                masks = [0xff, 0, 0, 0];
                if channels == 2 { masks = [0xff, 0, 0, 0xff00]; }
            } else {
                pfFlags = 0x40;
                masks = [0xff0000, 0xff00, 0xff, 0];
                if channels == 4 { masks = [0xff0000, 0xff00, 0xff, 0xff000000]; }
            }
            if channels == 2 or channels == 4 { pfFlags = pfFlags | 1; }
        },
        .bc1 => { fourCode = fourCC("DXT1"); pitch = blocks * 8; },
        .bc3 => { fourCode = fourCC("DXT5"); pitch = blocks * 16; },
        .bc4 => { fourCode = fourCC("ATI1"); pitch = blocks * 8; },
        .bc5 => { fourCode = fourCC("ATI2"); pitch = blocks * 16; }
    };
    var out: [UInt8] = [68, 68, 83, 32];
    appendUInt32(out, 124);
    // Caps, height, width and pixel format, plus pitch or linear size.
    var flags: Int64 = 0x1007;
    if compression == .none { flags = flags | 8; } else { flags = flags | 0x80000; }
    appendUInt32(out, flags);
    appendUInt32(out, height);
    appendUInt32(out, width);
    appendUInt32(out, pitch);
    for _ in 0..<13 { appendUInt32(out, 0); }
    appendUInt32(out, 32);
    appendUInt32(out, pfFlags);
    appendUInt32(out, fourCode);
    appendUInt32(out, bits);
    for m in masks { appendUInt32(out, m); }
    appendUInt32(out, 0x1000);
    for _ in 0..<4 { appendUInt32(out, 0); }
    if compression == .none {
        appendPlainPixels(out, image);
        return out;
    }
    out.reserveCapacity(out.count + pitch);
    var encoder = BlockEncoder();
    for by in 0..<((height + 3) / 4) {
        for bx in 0..<((width + 3) / 4) {
            encoder.load(image, bx * 4, by * 4);
            match compression {
                .bc1 => encoder.encodeColor(out, true),
                .bc3 => {
                    encoder.encodeChannel(out, 3);
                    encoder.encodeColor(out, false);
                },
                .bc4 => encoder.encodeChannel(out, 0),
                .bc5 => {
                    encoder.encodeChannel(out, 0);
                    encoder.encodeChannel(out, 1);
                },
                .none => ()
            };
        }
    }
    out
}

/// Rows in file order: BGR(A) for colour, as is for gray.
func appendPlainPixels(mutating out: Array[UInt8], image: RawImage) {
    let plane = image.planes(0);
    let channels = plane.layout.channels.count;
    out.reserveCapacity(out.count + image.width * image.height * channels);
    for y in 0..<image.height {
        let start = y * plane.strideBytes;
        if channels < 3 {
            for i in 0..<(image.width * channels) { out.append(plane.bytes(start + i)); }
            continue;
        }
        for x in 0..<image.width {
            let p = start + x * channels;
            out.append(plane.bytes(p + 2));
            out.append(plane.bytes(p + 1));
            out.append(plane.bytes(p));
            if channels == 4 { out.append(plane.bytes(p + 3)); }
        }
    }
}

/// One 4x4 block as RGBA integers, with scratch space reused across blocks.
struct BlockEncoder {
    var pixels: Array[Int64];
    var palette: Array[Int64];
    var indices: Array[Int64];
    /// False for the copies standing in past the image's edge: they're
    /// left out of the fit, since nothing shows them.
    var inside: Array[Bool];

    init() {
        self.pixels = Array[Int64](repeating: 0, count: 64);
        self.palette = Array[Int64](repeating: 0, count: 16);
        self.indices = Array[Int64](repeating: 0, count: 16);
        self.inside = Array[Bool](repeating: true, count: 16);
    }

    /// Reads the block at (`x0`, `y0`), repeating the last row and column
    /// past the image's edge. Gray fills R, G and B; missing alpha is 255.
    mutating func load(image: RawImage, x0: Int64, y0: Int64) {
        let plane = image.planes(0);
        let channels = plane.layout.channels.count;
        for i in 0..<16 {
            var x = x0 + i % 4;
            var y = y0 + i / 4;
            if x >= image.width { x = image.width - 1; }
            if y >= image.height { y = image.height - 1; }
            self.inside(i) = x == x0 + i % 4 and y == y0 + i / 4;
            let p = y * plane.strideBytes + x * channels;
            let o = i * 4;
            if channels < 3 {
                let v = Int64(from: plane.bytes(p));
                self.pixels(o) = v;
                self.pixels(o + 1) = v;
                self.pixels(o + 2) = v;
                self.pixels(o + 3) = 255;
                if channels == 2 { self.pixels(o + 3) = Int64(from: plane.bytes(p + 1)); }
                continue;
            }
            for k in 0..<3 { self.pixels(o + k) = Int64(from: plane.bytes(p + k)); }
            self.pixels(o + 3) = 255;
            if channels == 4 { self.pixels(o + 3) = Int64(from: plane.bytes(p + 3)); }
        }
    }

    /// A BC1 colour block. With `allowAlpha` (BC1 proper), a block with any
    /// alpha under 128 uses the three-colour mode and its transparent index.
    mutating func encodeColor(mutating out: Array[UInt8], allowAlpha: Bool) {
        var transparent = false;
        if allowAlpha {
            for i in 0..<16 { if self.pixels(i * 4 + 3) < 128 { transparent = true; } }
        }
        // Endpoints from the opaque pixels (all of them unless transparent).
        var ends = self.fitColor(transparent, 3);
        if not transparent {
            // Refine by least squares against the chosen indices.
            for _ in 0..<2 {
                self.chooseColorIndices(ends.0, ends.1, false, true);
                ends = self.refineColor(ends);
            }
        }
        var c0 = ends.0;
        var c1 = ends.1;
        // Mode is set by endpoint order: c0 > c1 for four colours.
        if transparent {
            if c0 > c1 { let t = c0; c0 = c1; c1 = t; }
        } else if c0 < c1 {
            let t = c0;
            c0 = c1;
            c1 = t;
        }
        let fourColor = not allowAlpha;
        self.chooseColorIndices(c0, c1, transparent, fourColor);
        if allowAlpha and c0 == c1 and not transparent {
            // Equal endpoints read as three-colour mode; index 0 is exact.
            for i in 0..<16 { self.indices(i) = 0; }
        }
        out.append(UInt8(truncating: c0));
        out.append(UInt8(truncating: c0 >> 8));
        out.append(UInt8(truncating: c1));
        out.append(UInt8(truncating: c1 >> 8));
        var word: Int64 = 0;
        for i in 0..<16 { word = word | (self.indices(i) << (i * 2)); }
        appendUInt32(out, word);
    }

    /// Endpoints (as RGB565) spanning the colours along their principal
    /// axis. Skips pixels with alpha under 128 when `skipTransparent`.
    func fitColor(skipTransparent: Bool, iterations: Int64) -> (Int64, Int64) {
        var mean: [Float64] = [0.0, 0.0, 0.0];
        var n: Int64 = 0;
        for i in 0..<16 {
            if not self.counts(i, skipTransparent) { continue; }
            for k in 0..<3 { mean(k) = mean(k) + Float64(rounding: self.pixels(i * 4 + k)); }
            n += 1;
        }
        if n == 0 { return (0, 0); }
        let count = Float64(rounding: n);
        for k in 0..<3 { mean(k) = mean(k) / count; }
        // Covariance, then the principal axis by power iteration.
        var cov: [Float64] = [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0];
        for i in 0..<16 {
            if not self.counts(i, skipTransparent) { continue; }
            for a in 0..<3 {
                let da = Float64(rounding: self.pixels(i * 4 + a)) - mean(a);
                for b in 0..<3 {
                    let db = Float64(rounding: self.pixels(i * 4 + b)) - mean(b);
                    cov(a * 3 + b) = cov(a * 3 + b) + da * db;
                }
            }
        }
        var axis: [Float64] = [1.0, 1.0, 1.0];
        for _ in 0..<(iterations + 4) {
            var next: [Float64] = [0.0, 0.0, 0.0];
            var largest = 0.0;
            for a in 0..<3 {
                for b in 0..<3 { next(a) = next(a) + cov(a * 3 + b) * axis(b); }
                var m = next(a);
                if m < 0.0 { m = 0.0 - m; }
                if m > largest { largest = m; }
            }
            if largest == 0.0 { break; }
            for a in 0..<3 { axis(a) = next(a) / largest; }
        }
        // The extreme projections become the endpoints.
        var low = 1.0e300;
        var high = -1.0e300;
        for i in 0..<16 {
            if not self.counts(i, skipTransparent) { continue; }
            var t = 0.0;
            for k in 0..<3 { t = t + (Float64(rounding: self.pixels(i * 4 + k)) - mean(k)) * axis(k); }
            if t < low { low = t; }
            if t > high { high = t; }
        }
        var lengthSquared = 0.0;
        for k in 0..<3 { lengthSquared = lengthSquared + axis(k) * axis(k); }
        if lengthSquared == 0.0 { lengthSquared = 1.0; }
        var a: [Float64] = [0.0, 0.0, 0.0];
        var b: [Float64] = [0.0, 0.0, 0.0];
        for k in 0..<3 {
            a(k) = mean(k) + axis(k) * high / lengthSquared;
            b(k) = mean(k) + axis(k) * low / lengthSquared;
        }
        (pack565(a), pack565(b))
    }

    /// Whether pixel `i` takes part in the colour fit.
    func counts(i: Int64, skipTransparent: Bool) -> Bool {
        self.inside(i) and not (skipTransparent and self.pixels(i * 4 + 3) < 128)
    }

    /// Least-squares endpoints for the current four-colour indices; keeps
    /// `fallback` when every pixel has the same weight.
    func refineColor(fallback: (Int64, Int64)) -> (Int64, Int64) {
        // Index order 0, 2, 3, 1 runs from c0 to c1 in thirds.
        var alphaAlpha = 0.0;
        var alphaBeta = 0.0;
        var betaBeta = 0.0;
        var ax: [Float64] = [0.0, 0.0, 0.0];
        var bx: [Float64] = [0.0, 0.0, 0.0];
        for i in 0..<16 {
            if not self.inside(i) { continue; }
            var w = 0.0;
            match self.indices(i) {
                1 => { w = 1.0; },
                2 => { w = 1.0 / 3.0; },
                3 => { w = 2.0 / 3.0; },
                _ => ()
            };
            let u = 1.0 - w;
            alphaAlpha = alphaAlpha + u * u;
            alphaBeta = alphaBeta + u * w;
            betaBeta = betaBeta + w * w;
            for k in 0..<3 {
                let v = Float64(rounding: self.pixels(i * 4 + k));
                ax(k) = ax(k) + u * v;
                bx(k) = bx(k) + w * v;
            }
        }
        let det = alphaAlpha * betaBeta - alphaBeta * alphaBeta;
        if det < 1.0e-9 and det > -1.0e-9 { return fallback; }
        var a: [Float64] = [0.0, 0.0, 0.0];
        var b: [Float64] = [0.0, 0.0, 0.0];
        for k in 0..<3 {
            a(k) = (ax(k) * betaBeta - bx(k) * alphaBeta) / det;
            b(k) = (bx(k) * alphaAlpha - ax(k) * alphaBeta) / det;
        }
        let refined = (pack565(a), pack565(b));
        // Keep whichever pair reconstructs the block better.
        if self.colorError(refined.0, refined.1) < self.colorError(fallback.0, fallback.1) { refined } else { fallback }
    }

    /// Squared error of the best four-colour encoding with these endpoints.
    func colorError(c0: Int64, c1: Int64) -> Int64 {
        var palette = Array[Int64](repeating: 0, count: 16);
        colorPalette(c0, c1, true, palette);
        var total: Int64 = 0;
        for i in 0..<16 {
            if not self.inside(i) { continue; }
            var best = Int64.maxValue;
            for j in 0..<4 {
                let d = colorDistance(self.pixels, i * 4, palette, j * 4);
                if d < best { best = d; }
            }
            total += best;
        }
        total
    }

    /// The nearest palette entry for each pixel. Transparent pixels take
    /// index 3 in the three-colour mode.
    mutating func chooseColorIndices(c0: Int64, c1: Int64, transparent: Bool, fourColor: Bool) {
        colorPalette(c0, c1, fourColor, self.palette);
        var entries: Int64 = 4;
        if transparent { entries = 3; }
        for i in 0..<16 {
            if transparent and self.pixels(i * 4 + 3) < 128 {
                self.indices(i) = 3;
                continue;
            }
            var best = Int64.maxValue;
            var index: Int64 = 0;
            for j in 0..<entries {
                let d = colorDistance(self.pixels, i * 4, self.palette, j * 4);
                if d < best {
                    best = d;
                    index = j;
                }
            }
            self.indices(i) = index;
        }
    }

    /// One BC4-style block for channel `channel`: tries the eight-value
    /// mode and the six-value mode (with exact 0 and 255) and keeps the
    /// one with less error.
    mutating func encodeChannel(mutating out: Array[UInt8], channel: Int64) {
        var low: Int64 = 255;
        var high: Int64 = 0;
        var innerLow: Int64 = 255;
        var innerHigh: Int64 = 0;
        for i in 0..<16 {
            let v = self.pixels(i * 4 + channel);
            if v < low { low = v; }
            if v > high { high = v; }
            if v != 0 and v != 255 {
                if v < innerLow { innerLow = v; }
                if v > innerHigh { innerHigh = v; }
            }
        }
        if innerLow > innerHigh {
            innerLow = 0;
            innerHigh = 255;
        }
        var bestA0 = high;
        var bestA1 = low;
        var bestError = self.channelIndices(channel, high, low);
        if high == low { bestError = 0; }
        let sixError = self.channelIndices(channel, innerLow, innerHigh);
        if sixError < bestError {
            bestA0 = innerLow;
            bestA1 = innerHigh;
        }
        // Recompute the winner's indices (the last call may have been the loser).
        let _ = self.channelIndices(channel, bestA0, bestA1);
        out.append(UInt8(truncating: bestA0));
        out.append(UInt8(truncating: bestA1));
        var word: Int64 = 0;
        for i in 0..<16 { word = word | (self.indices(i) << (i * 3)); }
        for k in 0..<6 { out.append(UInt8(truncating: word >> (k * 8))); }
    }

    /// Nearest palette entries for channel `channel`; returns the squared error.
    mutating func channelIndices(channel: Int64, a0: Int64, a1: Int64) -> Int64 {
        alphaPalette(a0, a1, self.palette);
        var total: Int64 = 0;
        for i in 0..<16 {
            let v = self.pixels(i * 4 + channel);
            var best = Int64.maxValue;
            var index: Int64 = 0;
            for j in 0..<8 {
                let d = (v - self.palette(j)) * (v - self.palette(j));
                if d < best {
                    best = d;
                    index = j;
                }
            }
            self.indices(i) = index;
            total += best;
        }
        total
    }
}

func colorDistance(pixels: Array[Int64], at: Int64, palette: Array[Int64], entry: Int64) -> Int64 {
    let dr = pixels(at) - palette(entry);
    let dg = pixels(at + 1) - palette(entry + 1);
    let db = pixels(at + 2) - palette(entry + 2);
    dr * dr + dg * dg + db * db
}

/// An RGB colour (0 to 255, clamped) as RGB565, rounding each channel.
func pack565(color: Array[Float64]) -> Int64 {
    (quantize(color(0), 31) << 11) | (quantize(color(1), 63) << 5) | quantize(color(2), 31)
}

func quantize(value: Float64, levels: Int64) -> Int64 {
    var v = value;
    if v < 0.0 { v = 0.0; }
    if v > 255.0 { v = 255.0; }
    Int64(truncating: v * Float64(rounding: levels) / 255.0 + 0.5)
}
