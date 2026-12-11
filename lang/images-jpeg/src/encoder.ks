module images.jpeg

import images.(RawImage, ImageError, PixelLayout, ImageMetadata)

// The JPEG encoder: color conversion, downsampling, the forward DCT and
// quantization, each a transcription of libjpeg-turbo's defaults
// (jccolor.c, jcsample.c, jcprepct.c, jfdctint.c "islow", jcdctmgr.c and
// jccoefct.c), so files match what Pillow writes byte for byte. Entropy
// coding is in entropy.ks.

/// How much the encoder shrinks the two chroma planes.
@derive(Equatable)
public enum ChromaSubsampling {
    /// 4:4:4: full-resolution chroma.
    case none
    /// 4:2:2: half the width.
    case halfWidth
    /// 4:2:0: half the width and half the height, the libjpeg default.
    case halfWidthAndHeight
}

/// One component's sampling and its quantized coefficients.
struct EncoderComponent {
    let id: Int64;
    let h: Int64;
    let v: Int64;
    let quantTable: Int64;
    let widthInBlocks: Int64;
    let heightInBlocks: Int64;
    /// Blocks per row and column in the MCU grid, dummy blocks included.
    let blocksPerLine: Int64;
    let blocksPerColumn: Int64;
    /// 64 natural-order coefficients per block, row-major over the grid.
    var coefficients: Array[Int64];
}

let stdLuminanceQuant: Array[Int64] = [
    16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55,
    14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
    18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99
];

let stdChrominanceQuant: Array[Int64] = [
    17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99
];

/// jpeg_quality_scaling then jpeg_add_quant_table with force_baseline:
/// a natural-order table with entries from 1 to 255.
func scaledQuantTable(base: Array[Int64], quality: Int64) -> Array[Int64] {
    var q = quality;
    if q <= 0 { q = 1; }
    if q > 100 { q = 100; }
    var scale: Int64 = 200 - q * 2;
    if q < 50 { scale = 5000 / q; }
    var out = Array[Int64](repeating: 0, count: 64);
    for i in 0..<64 {
        var value = (base(i) * scale + 50) / 100;
        if value <= 0 { value = 1; }
        if value > 255 { value = 255; }
        out(i) = value;
    }
    out
}

/// compute_reciprocal for 16-bit DCT elements (libjpeg-turbo's SIMD
/// build): (reciprocal, correction, shift) for dividing by `divisor`.
struct Reciprocal {
    let reciprocal: Int64;
    let correction: Int64;
    let shift: Int64;

    init(divisor divisor: Int64) {
        var b: Int64 = 0;
        while (divisor >> (b + 1)) != 0 { b = b + 1; }
        var r = 16 + b;
        var fq = (1 << r) / divisor;
        let fr = (1 << r) % divisor;
        var c = divisor / 2;
        if fr == 0 {
            fq = fq >> 1;
            r = r - 1;
        } else if fr <= divisor / 2 {
            c = c + 1;
        } else {
            fq = fq + 1;
        }
        self.reciprocal = fq;
        self.correction = c;
        self.shift = r;
    }

    /// quantize(): divides with rounding, symmetric around zero.
    func apply(value: Int64) -> Int64 {
        if value < 0 { return 0 - ((((0 - value) + self.correction) * self.reciprocal) >> self.shift); }
        ((value + self.correction) * self.reciprocal) >> self.shift
    }
}

/// Converts interleaved gray8 or rgb8 pixels to full-resolution
/// component planes `paddedWidth` × `paddedHeight`, replicating the
/// last column and row (expand_right_edge, expand_bottom_edge).
func componentPlanes(image: RawImage, paddedWidth: Int64, paddedHeight: Int64) -> Array[Array[UInt8]] {
    let width = image.width;
    let height = image.height;
    let plane = image.planes(0);
    let channels = image.layout.channels.count;
    let src = plane.bytes.asUnsafeSlice().pointer;
    var count: Int64 = 3;
    if channels == 1 { count = 1; }
    var planes: Array[Array[UInt8]] = [];
    for _ in 0..<count { planes.append(Array[UInt8](repeating: 0, count: paddedWidth * paddedHeight)); }
    var y0 = planes(0);
    var cb = Array[UInt8](repeating: 0, count: 0);
    var cr = Array[UInt8](repeating: 0, count: 0);
    if count == 3 {
        cb = planes(1);
        cr = planes(2);
    }
    planes = [];
    // FIX(x) = round(x * 65536).
    let ry: Int64 = 19595;
    let gy: Int64 = 38470;
    let by: Int64 = 7471;
    let rcb: Int64 = 11059;
    let gcb: Int64 = 21709;
    let half: Int64 = 32768;
    let gcr: Int64 = 27439;
    let bcr: Int64 = 5329;
    let oneHalf: Int64 = 1 << 15;
    let chromaOffset: Int64 = (128 << 16) + oneHalf - 1;
    for y in 0..<paddedHeight {
        var sy = y;
        if sy >= height { sy = height - 1; }
        let row = src.offset(by: sy * plane.strideBytes);
        let out = y * paddedWidth;
        for x in 0..<paddedWidth {
            var sx = x;
            if sx >= width { sx = width - 1; }
            let p = row.offset(by: sx * channels);
            if count == 1 {
                y0(out + x) = unsafe p.read();
                continue;
            }
            let r = unsafe Int64(from: p.read());
            let g = unsafe Int64(from: p.offset(by: 1).read());
            let b = unsafe Int64(from: p.offset(by: 2).read());
            y0(out + x) = UInt8(truncating: (ry * r + gy * g + by * b + oneHalf) >> 16);
            cb(out + x) = UInt8(truncating: ((0 - rcb) * r - gcb * g + half * b + chromaOffset) >> 16);
            cr(out + x) = UInt8(truncating: (half * r - gcr * g - bcr * b + chromaOffset) >> 16);
        }
    }
    planes.append(y0);
    if count == 3 {
        planes.append(cb);
        planes.append(cr);
    }
    planes
}

/// Downsamples a padded full-resolution plane to one component's plane
/// of `widthInBlocks * 8` by `heightInBlocks * 8` samples. Rows past the
/// image's last row group repeat the last downsampled row, as
/// jcprepct.c pads after downsampling.
func downsample(full: Array[UInt8], fullStride: Int64, factorH: Int64, factorV: Int64, realRows: Int64, width: Int64, height: Int64) -> Array[UInt8] {
    var out = Array[UInt8](repeating: 0, count: width * height);
    for y in 0..<height {
        var sy = y;
        if sy >= realRows { sy = realRows - 1; }
        let r0 = sy * factorV * fullStride;
        for x in 0..<width {
            if factorH == 1 and factorV == 1 {
                out(y * width + x) = full(r0 + x);
                continue;
            }
            if factorV == 1 {
                // h2v1: bias 0, 1, 0, 1, ...
                let sum = Int64(from: full(r0 + 2 * x)) + Int64(from: full(r0 + 2 * x + 1)) + (x & 1);
                out(y * width + x) = UInt8(truncating: sum >> 1);
                continue;
            }
            // h2v2: bias 1, 2, 1, 2, ...
            let r1 = r0 + fullStride;
            let sum = Int64(from: full(r0 + 2 * x)) + Int64(from: full(r0 + 2 * x + 1)) + Int64(from: full(r1 + 2 * x)) + Int64(from: full(r1 + 2 * x + 1)) + 1 + (x & 1);
            out(y * width + x) = UInt8(truncating: sum >> 2);
        }
    }
    out
}

/// jpeg_fdct_islow on 64 level-shifted samples, in place.
func forwardDct(mutating d: Array[Int64]) {
    let constBits: Int64 = 13;
    let pass1Bits: Int64 = 2;
    for pass in 0..<2 {
        for i in 0..<8 {
            // Rows first, then columns.
            var base = i * 8;
            var step: Int64 = 1;
            if pass == 1 {
                base = i;
                step = 8;
            }
            let tmp0 = d(base) + d(base + 7 * step);
            var tmp7 = d(base) - d(base + 7 * step);
            let tmp1 = d(base + step) + d(base + 6 * step);
            var tmp6 = d(base + step) - d(base + 6 * step);
            let tmp2 = d(base + 2 * step) + d(base + 5 * step);
            var tmp5 = d(base + 2 * step) - d(base + 5 * step);
            let tmp3 = d(base + 3 * step) + d(base + 4 * step);
            var tmp4 = d(base + 3 * step) - d(base + 4 * step);
            let tmp10 = tmp0 + tmp3;
            let tmp13 = tmp0 - tmp3;
            let tmp11 = tmp1 + tmp2;
            let tmp12 = tmp1 - tmp2;
            var oddShift = constBits - pass1Bits;
            if pass == 0 {
                d(base) = (tmp10 + tmp11) << pass1Bits;
                d(base + 4 * step) = (tmp10 - tmp11) << pass1Bits;
            } else {
                oddShift = constBits + pass1Bits;
                d(base) = descale(tmp10 + tmp11, pass1Bits);
                d(base + 4 * step) = descale(tmp10 - tmp11, pass1Bits);
            }
            let z = (tmp12 + tmp13) * fix0541196100;
            d(base + 2 * step) = descale(z + tmp13 * fix0765366865, oddShift);
            d(base + 6 * step) = descale(z - tmp12 * fix1847759065, oddShift);
            var z1 = tmp4 + tmp7;
            var z2 = tmp5 + tmp6;
            var z3 = tmp4 + tmp6;
            var z4 = tmp5 + tmp7;
            let z5 = (z3 + z4) * fix1175875602;
            tmp4 = tmp4 * fix0298631336;
            tmp5 = tmp5 * fix2053119869;
            tmp6 = tmp6 * fix3072711026;
            tmp7 = tmp7 * fix1501321110;
            z1 = 0 - z1 * fix0899976223;
            z2 = 0 - z2 * fix2562915447;
            z3 = 0 - z3 * fix1961570560 + z5;
            z4 = 0 - z4 * fix0390180644 + z5;
            d(base + 7 * step) = descale(tmp4 + z1 + z3, oddShift);
            d(base + 5 * step) = descale(tmp5 + z2 + z4, oddShift);
            d(base + 3 * step) = descale(tmp6 + z2 + z3, oddShift);
            d(base + step) = descale(tmp7 + z1 + z4, oddShift);
        }
    }
}

/// Transforms and quantizes every real block of a component plane, then
/// fills the MCU grid's dummy blocks (jccoefct.c): all-zero AC, and the
/// DC of the last real block to the left, or of the MCU's last block in
/// the row above for dummy rows.
func transformComponent(mutating c: EncoderComponent, samples: Array[UInt8], stride: Int64, divisors: Array[Reciprocal]) {
    var work = Array[Int64](repeating: 0, count: 64);
    c.coefficients = Array[Int64](repeating: 0, count: c.blocksPerLine * c.blocksPerColumn * 64);
    for by in 0..<c.heightInBlocks {
        for bx in 0..<c.widthInBlocks {
            for r in 0..<8 {
                let row = (by * 8 + r) * stride + bx * 8;
                for k in 0..<8 { work(r * 8 + k) = Int64(from: samples(row + k)) - 128; }
            }
            forwardDct(work);
            let at = (by * c.blocksPerLine + bx) * 64;
            for i in 0..<64 { c.coefficients(at + i) = divisors(i).apply(work(i)); }
        }
        for bx in c.widthInBlocks..<c.blocksPerLine {
            let at = (by * c.blocksPerLine + bx) * 64;
            c.coefficients(at) = c.coefficients(at - 64);
        }
    }
    for by in c.heightInBlocks..<c.blocksPerColumn {
        for bx in 0..<c.blocksPerLine {
            let mcuLast = (bx / c.h) * c.h + c.h - 1;
            c.coefficients((by * c.blocksPerLine + bx) * 64) = c.coefficients(((by - 1) * c.blocksPerLine + mcuLast) * 64);
        }
    }
}

/// Encodes gray8 or rgb8 pixels as a JFIF file.
func encodeJpeg(image: RawImage, quality: Int64, subsampling: ChromaSubsampling, progressive: Bool, optimize: Bool, metadata: ImageMetadata?) -> Array[UInt8] {
    let width = image.width;
    let height = image.height;
    let gray = image.layout.channels.count == 1;
    var maxH: Int64 = 1;
    var maxV: Int64 = 1;
    if not gray {
        if subsampling != .none { maxH = 2; }
        if subsampling == .halfWidthAndHeight { maxV = 2; }
    }
    let quant: Array[Array[Int64]] = [scaledQuantTable(stdLuminanceQuant, quality), scaledQuantTable(stdChrominanceQuant, quality)];
    var divisors: Array[Array[Reciprocal]] = [];
    for t in 0..<2 {
        var row: [Reciprocal] = [];
        for i in 0..<64 { row.append(Reciprocal(divisor: quant(t)(i) << 3)); }
        divisors.append(row);
    }
    let mcusPerRow = ceilDivide(width, 8 * maxH);
    let mcuRows = ceilDivide(height, 8 * maxV);
    let paddedWidth = mcusPerRow * 8 * maxH;
    // Full-resolution rows: the image padded to a whole row group.
    let fullRows = ceilDivide(height, maxV) * maxV;
    let planes = componentPlanes(image, paddedWidth, fullRows);
    var components: [EncoderComponent] = [];
    for ci in 0..<planes.count {
        var h: Int64 = 1;
        var v: Int64 = 1;
        var table: Int64 = 1;
        if ci == 0 {
            h = maxH;
            v = maxV;
            table = 0;
        }
        let compWidth = ceilDivide(width * h, maxH);
        let compHeight = ceilDivide(height * v, maxV);
        let widthInBlocks = ceilDivide(compWidth, 8);
        let heightInBlocks = ceilDivide(compHeight, 8);
        var blocksPerLine = mcusPerRow * h;
        var blocksPerColumn = mcuRows * v;
        if planes.count == 1 {
            blocksPerLine = widthInBlocks;
            blocksPerColumn = heightInBlocks;
        }
        var c = EncoderComponent(id: ci + 1, h: h, v: v, quantTable: table, widthInBlocks: widthInBlocks, heightInBlocks: heightInBlocks, blocksPerLine: blocksPerLine, blocksPerColumn: blocksPerColumn, coefficients: []);
        let sampleWidth = widthInBlocks * 8;
        let samples = downsample(planes(ci), paddedWidth, maxH / h, maxV / v, fullRows * v / maxV, sampleWidth, heightInBlocks * 8);
        transformComponent(c, samples, sampleWidth, divisors(table));
        components.append(c);
    }
    var out: [UInt8] = [0xFF, 0xD8];
    writeJfif(out);
    if let .Some(m) = metadata { writeMetadata(out, m); }
    writeQuantTable(out, 0, quant(0));
    if components.count > 1 { writeQuantTable(out, 1, quant(1)); }
    var sof: Int64 = 0xC0;
    if progressive { sof = 0xC2; }
    writeFrameHeader(out, sof, width, height, components);
    if progressive {
        writeProgressiveScans(out, components);
    } else {
        writeBaselineScan(out, components, optimize);
    }
    out.append(0xFF);
    out.append(0xD9);
    out
}
