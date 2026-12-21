module images

// Color quantization: turns an rgba8 image into palette indices for
// formats that store palettes (GIF, PNG palette images). Images with few
// enough colors keep them exactly; others get a median-cut palette built
// from a 6-bit-per-channel histogram, mapped to the nearest entry and
// optionally Floyd–Steinberg dithered.

/// An image as palette indices: one byte per pixel, rows packed.
///
/// # Examples
///
/// ```
/// let indexed = IndexedImage(quantizing: photo, maxColors: 256, dither: true);
/// print(indexed.palette.count / 3);
/// ```
public struct IndexedImage {
    public let width: Int64;
    public let height: Int64;
    /// `width * height` indices into `palette`.
    public var indices: Array[UInt8];
    /// RGB triples; at most 256 entries.
    public var palette: Array[UInt8];
    /// The entry used for transparent pixels (alpha below 128), or -1.
    public var transparentIndex: Int64;

    /// Quantizes an rgba8 image to at most `maxColors` entries (2 to 256),
    /// one of them reserved for transparency when any pixel has alpha
    /// below 128. Images that fit keep their exact colors, in order of
    /// first appearance.
    public init(quantizing image: Image[Rgba8], maxColors maxColors: Int64 = 256, dither dither: Bool = false) {
        self.width = image.width;
        self.height = image.height;
        var limit = maxColors;
        if limit > 256 { limit = 256; }
        if limit < 2 { limit = 2; }
        let rgba = packedRgba(image);
        let transparent = hasTransparency(rgba);
        var opaqueLimit = limit;
        if transparent { opaqueLimit = limit - 1; }
        let exact = exactPalette(rgba, opaqueLimit, transparent);
        if exact.palette.count > 0 or exact.transparentIndex >= 0 {
            self.indices = exact.indices;
            self.palette = exact.palette;
            self.transparentIndex = exact.transparentIndex;
            return;
        }
        let histogram = ColorHistogram(rgba);
        var palette = histogram.medianCut(opaqueLimit);
        var transparentIndex: Int64 = -1;
        if transparent {
            transparentIndex = palette.count / 3;
            palette.append(0);
            palette.append(0);
            palette.append(0);
        }
        self.indices = mapToPalette(rgba, self.width, self.height, palette, transparentIndex, dither);
        self.palette = palette;
        self.transparentIndex = transparentIndex;
    }
}

/// The image's pixels as tightly packed rgba8 bytes.
func packedRgba(image: Image[Rgba8]) -> Array[UInt8] {
    if image.stride == image.width { return image.bytes; }
    var out = Array[UInt8](repeating: 0, count: image.width * image.height * 4);
    for y in 0..<image.height {
        for x in 0..<(image.width * 4) {
            out(y * image.width * 4 + x) = image.bytes(y * image.stride * 4 + x);
        }
    }
    out
}

func hasTransparency(rgba: Array[UInt8]) -> Bool {
    var i: Int64 = 3;
    while i < rgba.count {
        if rgba(i) < 128 { return true; }
        i = i + 4;
    }
    false
}

/// The pixel's color as 0xRRGGBB.
func packedColor(rgba: Array[UInt8], at: Int64) -> Int64 {
    (Int64(from: rgba(at)) << 16) | (Int64(from: rgba(at + 1)) << 8) | Int64(from: rgba(at + 2))
}

/// Indexes the image with its own colors when it has at most `limit`
/// opaque ones. Returns an empty palette and no transparent index when it
/// has more.
func exactPalette(rgba: Array[UInt8], limit: Int64, transparent: Bool) -> IndexedPalette {
    let none = IndexedPalette(indices: [], palette: [], transparentIndex: -1);
    // Open addressing on 0xRRGGBB; 1024 slots hold 256 colors sparsely.
    let mask: Int64 = 1023;
    var keys = Array[Int64](repeating: -1, count: 1024);
    var values = Array[Int64](repeating: 0, count: 1024);
    var palette: [UInt8] = [];
    var indices = Array[UInt8](repeating: 0, count: rgba.count / 4);
    var transparentIndex: Int64 = -1;
    var lastColor: Int64 = -1;
    var lastIndex: Int64 = 0;
    for p in 0..<(rgba.count / 4) {
        let at = p * 4;
        if rgba(at + 3) < 128 {
            if transparentIndex < 0 {
                transparentIndex = palette.count / 3;
                palette.append(0);
                palette.append(0);
                palette.append(0);
            }
            indices(p) = UInt8(truncating: transparentIndex);
            continue;
        }
        let color = packedColor(rgba, at);
        if color == lastColor {
            indices(p) = UInt8(truncating: lastIndex);
            continue;
        }
        var slot = ((color * 2654435761) >> 12) & mask;
        while keys(slot) >= 0 and keys(slot) != color { slot = (slot + 1) & mask; }
        if keys(slot) < 0 {
            var opaque = palette.count / 3;
            if transparentIndex >= 0 { opaque = opaque - 1; }
            if opaque >= limit { return none; }
            keys(slot) = color;
            values(slot) = palette.count / 3;
            palette.append(UInt8(truncating: color >> 16));
            palette.append(UInt8(truncating: color >> 8));
            palette.append(UInt8(truncating: color));
        }
        lastColor = color;
        lastIndex = values(slot);
        indices(p) = UInt8(truncating: lastIndex);
    }
    // A fully transparent image still needs one entry.
    if palette.count == 0 { palette = [0, 0, 0]; }
    IndexedPalette(indices: indices, palette: palette, transparentIndex: transparentIndex)
}

struct IndexedPalette {
    var indices: Array[UInt8];
    var palette: Array[UInt8];
    var transparentIndex: Int64;
}

/// Bins per channel in the histogram.
let histogramSide: Int64 = 64;

func histogramBin(r: Int64, g: Int64, b: Int64) -> Int64 { ((r >> 2) << 12) | ((g >> 2) << 6) | (b >> 2) }

/// A box of histogram bins, bounds inclusive.
struct ColorBox {
    var low: Array[Int64];
    var high: Array[Int64];
    var count: Int64;
}

/// Opaque pixel counts and color sums per 6-bit-per-channel bin.
struct ColorHistogram {
    var counts: Array[Int64];
    var sums: Array[Int64];

    init(rgba: Array[UInt8]) {
        self.counts = Array[Int64](repeating: 0, count: 262144);
        self.sums = Array[Int64](repeating: 0, count: 262144 * 3);
        for p in 0..<(rgba.count / 4) {
            let at = p * 4;
            if rgba(at + 3) < 128 { continue; }
            let r = Int64(from: rgba(at));
            let g = Int64(from: rgba(at + 1));
            let b = Int64(from: rgba(at + 2));
            let bin = histogramBin(r, g, b);
            self.counts(bin) = self.counts(bin) + 1;
            self.sums(bin * 3) = self.sums(bin * 3) + r;
            self.sums(bin * 3 + 1) = self.sums(bin * 3 + 1) + g;
            self.sums(bin * 3 + 2) = self.sums(bin * 3 + 2) + b;
        }
    }

    func count(r: Int64, g: Int64, b: Int64) -> Int64 { self.counts((r << 12) | (g << 6) | b) }

    /// Shrinks `box` to its occupied bins and recounts it.
    func shrink(box: ColorBox) -> ColorBox {
        var r0 = histogramSide;
        var g0 = histogramSide;
        var b0 = histogramSide;
        var r1: Int64 = -1;
        var g1: Int64 = -1;
        var b1: Int64 = -1;
        var total: Int64 = 0;
        for r in box.low(0)..=box.high(0) {
            for g in box.low(1)..=box.high(1) {
                for b in box.low(2)..=box.high(2) {
                    let n = self.count(r, g, b);
                    if n == 0 { continue; }
                    total = total + n;
                    if r < r0 { r0 = r; }
                    if r > r1 { r1 = r; }
                    if g < g0 { g0 = g; }
                    if g > g1 { g1 = g; }
                    if b < b0 { b0 = b; }
                    if b > b1 { b1 = b; }
                }
            }
        }
        ColorBox(low: [r0, g0, b0], high: [r1, g1, b1], count: total)
    }

    /// Pixels in `box` per slice along `axis`, indexed from the box's low edge.
    func projection(box: ColorBox, axis: Int64) -> Array[Int64] {
        var out = Array[Int64](repeating: 0, count: box.high(axis) - box.low(axis) + 1);
        for r in box.low(0)..=box.high(0) {
            for g in box.low(1)..=box.high(1) {
                for b in box.low(2)..=box.high(2) {
                    var i = b - box.low(2);
                    if axis == 0 { i = r - box.low(0); }
                    if axis == 1 { i = g - box.low(1); }
                    out(i) = out(i) + self.count(r, g, b);
                }
            }
        }
        out
    }

    /// The mean color of `box` as an RGB triple.
    func mean(box: ColorBox) -> (Int64, Int64, Int64) {
        var sum = [0, 0, 0];
        for r in box.low(0)..=box.high(0) {
            for g in box.low(1)..=box.high(1) {
                for b in box.low(2)..=box.high(2) {
                    let bin = (r << 12) | (g << 6) | b;
                    if self.counts(bin) == 0 { continue; }
                    for k in 0..<3 { sum(k) = sum(k) + self.sums(bin * 3 + k); }
                }
            }
        }
        let n = box.count;
        ((sum(0) + n / 2) / n, (sum(1) + n / 2) / n, (sum(2) + n / 2) / n)
    }

    /// Splits boxes until there are `limit` of them or none can split, then
    /// returns their mean colors as RGB triples. The box split next is the
    /// one with the most pixels times its longest side, cut at the pixel
    /// median along that side.
    func medianCut(limit: Int64) -> Array[UInt8] {
        var boxes: [ColorBox] = [];
        let all = self.shrink(ColorBox(low: [0, 0, 0], high: [histogramSide - 1, histogramSide - 1, histogramSide - 1], count: 0));
        if all.count > 0 { boxes.append(all); }
        while boxes.count < limit {
            var best: Int64 = -1;
            var bestScore: Int64 = 0;
            for i in 0..<boxes.count {
                let side = longestSide(boxes(i));
                let score = boxes(i).count * (boxes(i).high(side) - boxes(i).low(side));
                if score > bestScore {
                    bestScore = score;
                    best = i;
                }
            }
            if best < 0 { break; }
            let box = boxes(best);
            let axis = longestSide(box);
            let slices = self.projection(box, axis);
            // Cut after the slice where the running count reaches half,
            // keeping at least one slice on each side.
            var running: Int64 = 0;
            var cut: Int64 = 0;
            for i in 0..<(slices.count - 1) {
                running = running + slices(i);
                cut = i;
                if running * 2 >= box.count { break; }
            }
            var lowHalf = box;
            var highHalf = box;
            lowHalf.high(axis) = box.low(axis) + cut;
            highHalf.low(axis) = box.low(axis) + cut + 1;
            boxes(best) = self.shrink(lowHalf);
            boxes.append(self.shrink(highHalf));
        }
        var palette: [UInt8] = [];
        for box in boxes {
            let (r, g, b) = self.mean(box);
            palette.append(UInt8(truncating: r));
            palette.append(UInt8(truncating: g));
            palette.append(UInt8(truncating: b));
        }
        if palette.count == 0 { palette = [0, 0, 0]; }
        palette
    }
}

func longestSide(box: ColorBox) -> Int64 {
    var axis: Int64 = 0;
    for k in 1..<3 {
        if box.high(k) - box.low(k) > box.high(axis) - box.low(axis) { axis = k; }
    }
    axis
}

/// The palette entry nearest (r, g, b), skipping `skip`.
func nearestEntry(palette: Array[UInt8], skip: Int64, r: Int64, g: Int64, b: Int64) -> Int64 {
    var best: Int64 = 0;
    var bestDistance: Int64 = 1 << 62;
    for i in 0..<(palette.count / 3) {
        if i == skip { continue; }
        let dr = Int64(from: palette(i * 3)) - r;
        let dg = Int64(from: palette(i * 3 + 1)) - g;
        let db = Int64(from: palette(i * 3 + 2)) - b;
        let distance = dr * dr + dg * dg + db * db;
        if distance < bestDistance {
            bestDistance = distance;
            best = i;
        }
    }
    best
}

func clampChannel(value: Int64) -> Int64 {
    if value < 0 { return 0; }
    if value > 255 { return 255; }
    value
}

/// Maps each pixel to the palette entry nearest its histogram bin's
/// center, spreading the error to later pixels (7/16 right, 3/16, 5/16
/// and 1/16 on the next row) when `dither` is set.
func mapToPalette(rgba: Array[UInt8], width: Int64, height: Int64, palette: Array[UInt8], transparentIndex: Int64, dither: Bool) -> Array[UInt8] {
    var cache = Array[Int64](repeating: -1, count: 262144);
    var indices = Array[UInt8](repeating: 0, count: width * height);
    // Errors in 1/16ths for this row and the next, 3 channels, one
    // pixel of padding on each side.
    var current = Array[Int64](repeating: 0, count: (width + 2) * 3);
    var next = Array[Int64](repeating: 0, count: (width + 2) * 3);
    for y in 0..<height {
        for x in 0..<width {
            let p = y * width + x;
            let at = p * 4;
            if rgba(at + 3) < 128 {
                indices(p) = UInt8(truncating: transparentIndex);
                continue;
            }
            var r = Int64(from: rgba(at));
            var g = Int64(from: rgba(at + 1));
            var b = Int64(from: rgba(at + 2));
            let e = (x + 1) * 3;
            if dither {
                r = clampChannel(r + current(e) / 16);
                g = clampChannel(g + current(e + 1) / 16);
                b = clampChannel(b + current(e + 2) / 16);
            }
            let bin = histogramBin(r, g, b);
            if cache(bin) < 0 {
                cache(bin) = nearestEntry(palette, transparentIndex, ((r >> 2) << 2) | 2, ((g >> 2) << 2) | 2, ((b >> 2) << 2) | 2);
            }
            let index = cache(bin);
            indices(p) = UInt8(truncating: index);
            if not dither { continue; }
            spreadError(current, next, x, 0, r - Int64(from: palette(index * 3)));
            spreadError(current, next, x, 1, g - Int64(from: palette(index * 3 + 1)));
            spreadError(current, next, x, 2, b - Int64(from: palette(index * 3 + 2)));
        }
        if dither {
            current = next;
            next = Array[Int64](repeating: 0, count: (width + 2) * 3);
        }
    }
    indices
}

/// Floyd–Steinberg: 7/16 of channel `k`'s error to the right, 3/16, 5/16
/// and 1/16 below left, below and below right. Rows are padded by one
/// pixel on each side.
func spreadError(mutating current: Array[Int64], mutating next: Array[Int64], x: Int64, k: Int64, error: Int64) {
    current((x + 2) * 3 + k) = current((x + 2) * 3 + k) + error * 7;
    next(x * 3 + k) = next(x * 3 + k) + error * 3;
    next((x + 1) * 3 + k) = next((x + 1) * 3 + k) + error * 5;
    next((x + 2) * 3 + k) = next((x + 2) * 3 + k) + error;
}
