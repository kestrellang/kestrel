module images.jpeg

// The inverse DCT, chroma upsampling and color conversion, each a
// transcription of libjpeg-turbo's integer code (jidctint.c "islow",
// jdsample.c, jdcolor.c) so output matches it sample for sample.

/// Zigzag position → natural (row-major) position.
let zigzag: Array[Int64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63
];

// Fixed-point constants: round(x * 2^13).
let fix0298631336: Int64 = 2446;
let fix0390180644: Int64 = 3196;
let fix0541196100: Int64 = 4433;
let fix0765366865: Int64 = 6270;
let fix0899976223: Int64 = 7373;
let fix1175875602: Int64 = 9633;
let fix1501321110: Int64 = 12299;
let fix1847759065: Int64 = 15137;
let fix1961570560: Int64 = 16069;
let fix2053119869: Int64 = 16819;
let fix2562915447: Int64 = 20995;
let fix3072711026: Int64 = 25172;

/// libjpeg's DESCALE: divide by 2^n, rounding.
func descale(x: Int64, n: Int64) -> Int64 { (x + (1 << (n - 1))) >> n }

/// libjpeg's post-IDCT range limit: wraps like its 1024-entry table, then
/// clamps to 0...255 around the 128 center.
func idctLimit(x: Int64) -> UInt8 {
    var v = x & 1023;
    if v >= 512 { v = v - 1024; }
    v = v + 128;
    if v < 0 { return 0; }
    if v > 255 { return 255; }
    UInt8(truncating: v)
}

func clamp255(x: Int64) -> UInt8 {
    if x < 0 { return 0; }
    if x > 255 { return 255; }
    UInt8(truncating: x)
}

/// Inverse-transforms one block of coefficients (natural order) with its
/// quantization table, writing 8×8 samples to `out` at `at`, rows
/// `stride` apart. `work` is 72 entries of scratch.
func inverseDct(coefficients: Pointer[Int16], quant: Array[Int64], mutating work: Array[Int64], out: Pointer[UInt8], at: Int64, stride: Int64) {
    // Pass 1: columns into `work`, scaled up by 2^2.
    for column in 0..<8 {
        let c = coefficients.offset(by: column);
        var zero = true;
        for row in 1..<8 {
            if unsafe c.offset(by: row * 8).read() != 0 { zero = false; }
        }
        if zero {
            let dc = (unsafe Int64(from: c.read()) * quant(column)) << 2;
            for row in 0..<8 { work(row * 8 + column) = dc; }
            continue;
        }
        let q0 = unsafe Int64(from: c.read()) * quant(column);
        let q1 = unsafe Int64(from: c.offset(by: 8).read()) * quant(8 + column);
        let q2 = unsafe Int64(from: c.offset(by: 16).read()) * quant(16 + column);
        let q3 = unsafe Int64(from: c.offset(by: 24).read()) * quant(24 + column);
        let q4 = unsafe Int64(from: c.offset(by: 32).read()) * quant(32 + column);
        let q5 = unsafe Int64(from: c.offset(by: 40).read()) * quant(40 + column);
        let q6 = unsafe Int64(from: c.offset(by: 48).read()) * quant(48 + column);
        let q7 = unsafe Int64(from: c.offset(by: 56).read()) * quant(56 + column);
        idctPass(q0, q1, q2, q3, q4, q5, q6, q7, 13 - 2, work, column, 8);
    }
    // Pass 2: rows out, descaled by 2^(13 + 2 + 3).
    for row in 0..<8 {
        let w = row * 8;
        let dst = out.offset(by: at + row * stride);
        if work(w + 1) == 0 and work(w + 2) == 0 and work(w + 3) == 0 and work(w + 4) == 0 and work(w + 5) == 0 and work(w + 6) == 0 and work(w + 7) == 0 {
            let v = idctLimit(descale(work(w), 5));
            for i in 0..<8 { unsafe dst.offset(by: i).write(v); }
            continue;
        }
        // Entries 64...71 of `work` hold the row's results.
        idctPass(work(w), work(w + 1), work(w + 2), work(w + 3), work(w + 4), work(w + 5), work(w + 6), work(w + 7), 18, work, 64, 1);
        for i in 0..<8 { unsafe dst.offset(by: i).write(idctLimit(work(64 + i))); }
    }
}

/// The 1-D islow transform of pass 1, writing descaled results to `work`
/// at `start`, `step` apart.
func idctPass(x0: Int64, x1: Int64, x2: Int64, x3: Int64, x4: Int64, x5: Int64, x6: Int64, x7: Int64, shift: Int64, mutating work: Array[Int64], start: Int64, step: Int64) {
    // Even part.
    let z1 = (x2 + x6) * fix0541196100;
    let e2 = z1 - x6 * fix1847759065;
    let e3 = z1 + x2 * fix0765366865;
    let e0 = (x0 + x4) << 13;
    let e1 = (x0 - x4) << 13;
    let t10 = e0 + e3;
    let t13 = e0 - e3;
    let t11 = e1 + e2;
    let t12 = e1 - e2;
    // Odd part.
    var o0 = x7;
    var o1 = x5;
    var o2 = x3;
    var o3 = x1;
    var a1 = o0 + o3;
    var a2 = o1 + o2;
    var a3 = o0 + o2;
    var a4 = o1 + o3;
    let z5 = (a3 + a4) * fix1175875602;
    o0 = o0 * fix0298631336;
    o1 = o1 * fix2053119869;
    o2 = o2 * fix3072711026;
    o3 = o3 * fix1501321110;
    a1 = a1 * (0 - fix0899976223);
    a2 = a2 * (0 - fix2562915447);
    a3 = a3 * (0 - fix1961570560) + z5;
    a4 = a4 * (0 - fix0390180644) + z5;
    o0 = o0 + a1 + a3;
    o1 = o1 + a2 + a4;
    o2 = o2 + a2 + a3;
    o3 = o3 + a1 + a4;
    work(start) = descale(t10 + o3, shift);
    work(start + step * 7) = descale(t10 - o3, shift);
    work(start + step) = descale(t11 + o2, shift);
    work(start + step * 6) = descale(t11 - o2, shift);
    work(start + step * 2) = descale(t12 + o1, shift);
    work(start + step * 5) = descale(t12 - o1, shift);
    work(start + step * 3) = descale(t13 + o0, shift);
    work(start + step * 4) = descale(t13 - o0, shift);
}

/// YCbCr → RGB lookup tables (jdcolor.c build_ycc_rgb_table).
struct ColorTables {
    let crR: Array[Int64];
    let cbB: Array[Int64];
    let crG: Array[Int64];
    let cbG: Array[Int64];

    init() {
        var crR = Array[Int64](repeating: 0, count: 256);
        var cbB = Array[Int64](repeating: 0, count: 256);
        var crG = Array[Int64](repeating: 0, count: 256);
        var cbG = Array[Int64](repeating: 0, count: 256);
        let half: Int64 = 1 << 15;
        for i in 0..<256 {
            let x = i - 128;
            crR(i) = (91881 * x + half) >> 16;
            cbB(i) = (116130 * x + half) >> 16;
            crG(i) = (0 - 46802) * x;
            cbG(i) = (0 - 22554) * x + half;
        }
        self.crR = crR;
        self.cbB = cbB;
        self.crG = crG;
        self.cbG = cbG;
    }
}

/// One output row of a component, upsampled to full width into `out`.
/// `rowAt(r)` positions are rows of the component's sample plane.
func upsampleRow(component: Component, plane: Array[UInt8], y: Int64, maxH: Int64, maxV: Int64, width: Int64, mutating out: Array[UInt8]) {
    let hr = maxH / component.h;
    let vr = maxV / component.v;
    let stride = component.stride;
    let dw = component.downsampledWidth;
    let dh = component.downsampledHeight;
    let src = plane.asUnsafeSlice().pointer;
    out.ensureUnique();
    let dst = out.asUnsafeSlice().pointer;
    let fancy = hr == 2 and dw > 2 and (vr == 1 or vr == 2);
    if vr == 2 and (fancy or hr == 1) {
        // Triangular vertically: the nearer row weighs 3, the other 1.
        let inRow = y / 2;
        let lower = y % 2 == 1;
        var other = inRow - 1;
        if lower { other = inRow + 1; }
        if other < 0 { other = 0; }
        if other > dh - 1 { other = dh - 1; }
        let near = src.offset(by: inRow * stride);
        let far = src.offset(by: other * stride);
        if hr == 1 {
            // h1v2_fancy_upsample.
            var bias: Int64 = 1;
            if lower { bias = 2; }
            for x in 0..<width {
                let v = unsafe (Int64(from: near.offset(by: x).read()) * 3 + Int64(from: far.offset(by: x).read()) + bias) >> 2;
                unsafe dst.offset(by: x).write(UInt8(truncating: v));
            }
            return;
        }
        // h2v2_fancy_upsample: column sums, then triangular horizontally.
        var last = unsafe (Int64(from: near.read()) * 3 + Int64(from: far.read()));
        var this = last;
        var o: Int64 = 0;
        for x in 0..<dw {
            var next = this;
            if x + 1 < dw { next = unsafe (Int64(from: near.offset(by: x + 1).read()) * 3 + Int64(from: far.offset(by: x + 1).read())); }
            var left = (this * 3 + last + 8) >> 4;
            if x == 0 { left = (this * 4 + 8) >> 4; }
            var right = (this * 3 + next + 7) >> 4;
            if x == dw - 1 { right = (this * 4 + 7) >> 4; }
            if o < width { unsafe dst.offset(by: o).write(UInt8(truncating: left)); }
            if o + 1 < width { unsafe dst.offset(by: o + 1).write(UInt8(truncating: right)); }
            o = o + 2;
            last = this;
            this = next;
        }
        return;
    }
    let row = src.offset(by: (y / vr) * stride);
    if fancy {
        // h2v1_fancy_upsample: the edges keep their own sample.
        for x in 0..<dw {
            let sample = unsafe Int64(from: row.offset(by: x).read());
            var left = sample;
            if x > 0 { left = unsafe (sample * 3 + Int64(from: row.offset(by: x - 1).read()) + 1) >> 2; }
            var right = sample;
            if x < dw - 1 { right = unsafe (sample * 3 + Int64(from: row.offset(by: x + 1).read()) + 2) >> 2; }
            if 2 * x < width { unsafe dst.offset(by: 2 * x).write(UInt8(truncating: left)); }
            if 2 * x + 1 < width { unsafe dst.offset(by: 2 * x + 1).write(UInt8(truncating: right)); }
        }
        return;
    }
    // Box filter: replicate (h1v1 copies).
    for x in 0..<width {
        unsafe dst.offset(by: x).write(row.offset(by: x / hr).read());
    }
}
