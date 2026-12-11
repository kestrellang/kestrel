module images.webp

// VP8 macroblocks: mode parsing, residual tokens, intra prediction, the
// inverse transforms and the loop filter (libwebp's tree_dec.c,
// vp8_dec.c, frame_dec.c and dsp/dec.c).

/// Row stride of the per-macroblock work buffers, as libwebp's BPS.
let bps: Int64 = 32;
/// Offset of the macroblock's top-left sample in a work buffer, leaving
/// a row above and 8 columns to the left for borders.
let workOffset: Int64 = 40;
/// 4×4 block offsets within the luma work buffer.
let blockOffsets: Array[Int64] = [0, 4, 8, 12, 128, 132, 136, 140, 256, 260, 264, 268, 384, 388, 392, 396];

/// Intra modes: 4×4 modes 0-9; 16×16 and chroma use 0-3 (DC, TM, V, H),
/// and 4-6 for DC without top, without left, or without both.
let modeDc: Int64 = 0;
let modeTm: Int64 = 1;
let modeVe: Int64 = 2;
let modeHe: Int64 = 3;

struct MacroblockModes {
    let segment: Int64;
    let skip: Bool;
    let isI4x4: Bool;
    let modes: Array[Int64];
    let uvMode: Int64;
}

/// Decodes every macroblock, then runs the loop filter.
func decodeMacroblocks(mutating br: BoolReader, mutating partitions: Array[BoolReader], header: FrameHeader, quant: Array[Quant], probabilities: Array[Int64], skipProbability: Int64, filters: Array[FilterInfo], width: Int64, height: Int64) -> Result[YuvFrame, String] {
    let mbW = (width + 15) >> 4;
    let mbH = (height + 15) >> 4;
    var frame = YuvFrame(width: width, height: height, yStride: mbW * 16, uvStride: mbW * 8, y: Array[UInt8](repeating: 0, count: mbW * mbH * 256), u: Array[UInt8](repeating: 0, count: mbW * mbH * 64), v: Array[UInt8](repeating: 0, count: mbW * mbH * 64));
    var intraTop = Array[Int64](repeating: 0, count: mbW * 4);
    // Nonzero contexts per macroblock: 4 Y columns, 2 U, 2 V, then Y2.
    var nzTop = Array[Int64](repeating: 0, count: mbW * 9);
    var filterAt = Array[Int64](repeating: 0, count: mbW * mbH);
    var innerAt = Array[Bool](repeating: false, count: mbW * mbH);
    var coefficients = Array[Int16](repeating: 0, count: 384);
    var work = Array[UInt8](repeating: 0, count: bps * 18);
    var workU = Array[UInt8](repeating: 0, count: bps * 10);
    var workV = Array[UInt8](repeating: 0, count: bps * 10);
    var scratch = Array[Int64](repeating: 0, count: 16);
    for mby in 0..<mbH {
        var intraLeft: [Int64] = [0, 0, 0, 0];
        var nzLeft = Array[Int64](repeating: 0, count: 9);
        var row: [MacroblockModes] = [];
        for mbx in 0..<mbW { row.append(parseModes(br, header, skipProbability, intraTop, intraLeft, mbx)); }
        if br.eof { return .Err("VP8 header partition ended early"); }
        let part = mby & (partitions.count - 1);
        var tokens = partitions(part);
        for mbx in 0..<mbW {
            let modes = row(mbx);
            coefficients.ensureUnique();
            let cp = coefficients.asUnsafeSlice().pointer;
            for i in 0..<384 { unsafe cp.offset(by: i).write(0); }
            var nonzero = false;
            if modes.skip {
                for i in 0..<8 {
                    nzTop(mbx * 9 + i) = 0;
                    nzLeft(i) = 0;
                }
                if not modes.isI4x4 {
                    nzTop(mbx * 9 + 8) = 0;
                    nzLeft(8) = 0;
                }
            } else {
                nonzero = parseResiduals(tokens, modes.isI4x4, quant(modes.segment), probabilities, nzTop, mbx * 9, nzLeft, cp);
            }
            if tokens.eof { return .Err("VP8 data ended early"); }
            reconstruct(modes, mbx, mby, mbW, cp, frame, work, workU, workV, scratch);
            let index = mby * mbW + mbx;
            var i4x4: Int64 = 0;
            if modes.isI4x4 { i4x4 = 1; }
            filterAt(index) = modes.segment * 2 + i4x4;
            innerAt(index) = modes.isI4x4 or nonzero;
        }
        partitions(part) = tokens;
    }
    loopFilter(frame, header.simpleFilter, filters, filterAt, innerAt, mbW, mbH);
    .Ok(frame)
}

/// ParseIntraMode: segment, skip flag, luma and chroma modes.
func parseModes(mutating br: BoolReader, header: FrameHeader, skipProbability: Int64, mutating intraTop: Array[Int64], mutating intraLeft: Array[Int64], mbx: Int64) -> MacroblockModes {
    var segment: Int64 = 0;
    if header.updateMap {
        let probabilities = header.segmentProbabilities;
        if br.bit(probabilities(0)) == 0 {
            segment = br.bit(probabilities(1));
        } else {
            segment = br.bit(probabilities(2)) + 2;
        }
    }
    var skip = false;
    if skipProbability >= 0 { skip = br.bit(skipProbability) == 1; }
    let isI4x4 = br.bit(145) == 0;
    var modes = Array[Int64](repeating: 0, count: 16);
    if not isI4x4 {
        var mode = modeDc;
        if br.bit(156) == 1 {
            mode = modeHe;
            if br.bit(128) == 1 { mode = modeTm; }
        } else if br.bit(163) == 1 {
            mode = modeVe;
        }
        modes(0) = mode;
        for i in 0..<4 {
            intraTop(mbx * 4 + i) = mode;
            intraLeft(i) = mode;
        }
    } else {
        for y in 0..<4 {
            var mode = intraLeft(y);
            for x in 0..<4 {
                let p = (intraTop(mbx * 4 + x) * 10 + mode) * 9;
                mode = readSubblockMode(br, p);
                intraTop(mbx * 4 + x) = mode;
                modes(y * 4 + x) = mode;
            }
            intraLeft(y) = mode;
        }
    }
    var uvMode = modeDc;
    if br.bit(142) == 1 {
        uvMode = modeVe;
        if br.bit(114) == 1 {
            uvMode = modeHe;
            if br.bit(183) == 1 { uvMode = modeTm; }
        }
    }
    MacroblockModes(segment: segment, skip: skip, isI4x4: isI4x4, modes: modes, uvMode: uvMode)
}

/// The 4×4 mode tree, with probabilities from `bModesProba` at `p`.
func readSubblockMode(mutating br: BoolReader, p: Int64) -> Int64 {
    if br.bit(bModesProba(p)) == 0 { return 0; }
    if br.bit(bModesProba(p + 1)) == 0 { return 1; }
    if br.bit(bModesProba(p + 2)) == 0 { return 2; }
    if br.bit(bModesProba(p + 3)) == 0 {
        if br.bit(bModesProba(p + 4)) == 0 { return 3; }
        if br.bit(bModesProba(p + 5)) == 0 { return 4; }
        return 5;
    }
    if br.bit(bModesProba(p + 6)) == 0 { return 6; }
    if br.bit(bModesProba(p + 7)) == 0 { return 7; }
    if br.bit(bModesProba(p + 8)) == 0 { return 8; }
    9
}

/// Index of the probabilities for a coefficient type, band and context.
func probabilityIndex(kind: Int64, band: Int64, context: Int64) -> Int64 { ((kind * 8 + band) * 3 + context) * 11 }

/// GetCoeffs: one block's tokens from position `n`, dequantized into
/// `out` (natural order). Returns the position after the last nonzero
/// coefficient.
func readCoefficients(mutating r: BoolReader, probabilities: Array[Int64], kind: Int64, context: Int64, dcFactor: Int64, acFactor: Int64, first: Int64, out: Pointer[Int16]) -> Int64 {
    var n = first;
    var p = probabilityIndex(kind, bands(n), context);
    while n < 16 {
        if r.bit(probabilities(p)) == 0 { return n; }
        while r.bit(probabilities(p + 1)) == 0 {
            n = n + 1;
            if n == 16 { return 16; }
            p = probabilityIndex(kind, bands(n), 0);
        }
        var v: Int64 = 1;
        if r.bit(probabilities(p + 2)) == 0 {
            p = probabilityIndex(kind, bands(n + 1), 1);
        } else {
            v = largeValue(r, probabilities, p);
            p = probabilityIndex(kind, bands(n + 1), 2);
        }
        var factor = acFactor;
        if n == 0 { factor = dcFactor; }
        unsafe out.offset(by: scan4(n)).write(Int16(truncating: r.signed(v) * factor));
        n = n + 1;
    }
    16
}

/// GetLargeValue: token values of 2 and up.
func largeValue(mutating r: BoolReader, probabilities: Array[Int64], p: Int64) -> Int64 {
    if r.bit(probabilities(p + 3)) == 0 {
        if r.bit(probabilities(p + 4)) == 0 { return 2; }
        return 3 + r.bit(probabilities(p + 5));
    }
    if r.bit(probabilities(p + 6)) == 0 {
        if r.bit(probabilities(p + 7)) == 0 { return 5 + r.bit(159); }
        let high = 7 + 2 * r.bit(165);
        return high + r.bit(145);
    }
    let bit1 = r.bit(probabilities(p + 8));
    let bit0 = r.bit(probabilities(p + 9 + bit1));
    let category = 2 * bit1 + bit0;
    var table = cat3;
    if category == 1 { table = cat4; }
    if category == 2 { table = cat5; }
    if category == 3 { table = cat6; }
    var v: Int64 = 0;
    for probability in table { v = v + v + r.bit(probability); }
    v + 3 + (8 << category)
}

/// ParseResiduals: every block's coefficients, updating the nonzero
/// contexts. True if any coefficient is nonzero.
func parseResiduals(mutating r: BoolReader, isI4x4: Bool, q: Quant, probabilities: Array[Int64], mutating nzTop: Array[Int64], base: Int64, mutating nzLeft: Array[Int64], out: Pointer[Int16]) -> Bool {
    var first: Int64 = 0;
    var acKind: Int64 = 3;
    if not isI4x4 {
        // The Y2 block carries every luma block's DC through a WHT.
        var dc = Array[Int16](repeating: 0, count: 16);
        let context = nzTop(base + 8) + nzLeft(8);
        let nz = readCoefficients(r, probabilities, 1, context, q.y2Dc, q.y2Ac, 0, dc.asUnsafeSlice().pointer);
        var flag: Int64 = 0;
        if nz > 0 { flag = 1; }
        nzTop(base + 8) = flag;
        nzLeft(8) = flag;
        if nz > 1 {
            inverseWalshHadamard(dc, out);
        } else {
            let dc0 = Int16(truncating: (Int64(from: dc(0)) + 3) >> 3);
            for i in 0..<16 { unsafe out.offset(by: i * 16).write(dc0); }
        }
        first = 1;
        acKind = 0;
    }
    for y in 0..<4 {
        for x in 0..<4 {
            let context = nzLeft(y) + nzTop(base + x);
            let nz = readCoefficients(r, probabilities, acKind, context, q.y1Dc, q.y1Ac, first, out.offset(by: (y * 4 + x) * 16));
            var flag: Int64 = 0;
            if nz > first { flag = 1; }
            nzLeft(y) = flag;
            nzTop(base + x) = flag;
        }
    }
    for plane in 0..<2 {
        for y in 0..<2 {
            for x in 0..<2 {
                let context = nzLeft(4 + plane * 2 + y) + nzTop(base + 4 + plane * 2 + x);
                let nz = readCoefficients(r, probabilities, 2, context, q.uvDc, q.uvAc, 0, out.offset(by: (16 + plane * 4 + y * 2 + x) * 16));
                var flag: Int64 = 0;
                if nz > 0 { flag = 1; }
                nzLeft(4 + plane * 2 + y) = flag;
                nzTop(base + 4 + plane * 2 + x) = flag;
            }
        }
    }
    for i in 0..<384 {
        if unsafe out.offset(by: i).read() != 0 { return true; }
    }
    false
}

/// TransformWHT: Y2 coefficients to each luma block's DC.
func inverseWalshHadamard(input: Array[Int16], out: Pointer[Int16]) {
    var t = Array[Int64](repeating: 0, count: 16);
    for i in 0..<4 {
        let a0 = Int64(from: input(i)) + Int64(from: input(12 + i));
        let a1 = Int64(from: input(4 + i)) + Int64(from: input(8 + i));
        let a2 = Int64(from: input(4 + i)) - Int64(from: input(8 + i));
        let a3 = Int64(from: input(i)) - Int64(from: input(12 + i));
        t(i) = a0 + a1;
        t(8 + i) = a0 - a1;
        t(4 + i) = a3 + a2;
        t(12 + i) = a3 - a2;
    }
    for i in 0..<4 {
        let dc = t(i * 4) + 3;
        let a0 = dc + t(3 + i * 4);
        let a1 = t(1 + i * 4) + t(2 + i * 4);
        let a2 = t(1 + i * 4) - t(2 + i * 4);
        let a3 = dc - t(3 + i * 4);
        let o = out.offset(by: i * 64);
        unsafe o.write(Int16(truncating: (a0 + a1) >> 3));
        unsafe o.offset(by: 16).write(Int16(truncating: (a3 + a2) >> 3));
        unsafe o.offset(by: 32).write(Int16(truncating: (a0 - a1) >> 3));
        unsafe o.offset(by: 48).write(Int16(truncating: (a3 - a2) >> 3));
    }
}

func multiply1(a: Int64) -> Int64 { ((a * 20091) >> 16) + a }

func multiply2(a: Int64) -> Int64 { (a * 35468) >> 16 }

func clip255(v: Int64) -> UInt8 {
    if v < 0 { return 0; }
    if v > 255 { return 255; }
    UInt8(truncating: v)
}

/// TransformOne: adds one block's inverse DCT to the prediction at `at`.
/// A block with only a DC coefficient adds (dc + 4) >> 3 everywhere, as
/// the full transform would (libwebp's TransformDC).
func addTransform(coefficients: Pointer[Int16], mutating buffer: Array[UInt8], at: Int64, mutating t: Array[Int64]) {
    var acZero = true;
    for i in 1..<16 {
        if unsafe coefficients.offset(by: i).read() != 0 {
            acZero = false;
            break;
        }
    }
    if acZero {
        let dc = (unsafe Int64(from: coefficients.read()) + 4) >> 3;
        if dc == 0 { return; }
        for r in 0..<4 {
            let row = at + r * bps;
            for c in 0..<4 { buffer(row + c) = clip255(Int64(from: buffer(row + c)) + dc); }
        }
        return;
    }
    for i in 0..<4 {
        let c0 = unsafe Int64(from: coefficients.offset(by: i).read());
        let c4 = unsafe Int64(from: coefficients.offset(by: 4 + i).read());
        let c8 = unsafe Int64(from: coefficients.offset(by: 8 + i).read());
        let c12 = unsafe Int64(from: coefficients.offset(by: 12 + i).read());
        let a = c0 + c8;
        let b = c0 - c8;
        let c = multiply2(c4) - multiply1(c12);
        let d = multiply1(c4) + multiply2(c12);
        t(i * 4) = a + d;
        t(i * 4 + 1) = b + c;
        t(i * 4 + 2) = b - c;
        t(i * 4 + 3) = a - d;
    }
    for i in 0..<4 {
        let dc = t(i) + 4;
        let a = dc + t(8 + i);
        let b = dc - t(8 + i);
        let c = multiply2(t(4 + i)) - multiply1(t(12 + i));
        let d = multiply1(t(4 + i)) + multiply2(t(12 + i));
        let row = at + i * bps;
        buffer(row) = clip255(Int64(from: buffer(row)) + ((a + d) >> 3));
        buffer(row + 1) = clip255(Int64(from: buffer(row + 1)) + ((b + c) >> 3));
        buffer(row + 2) = clip255(Int64(from: buffer(row + 2)) + ((b - c) >> 3));
        buffer(row + 3) = clip255(Int64(from: buffer(row + 3)) + ((a - d) >> 3));
    }
}

/// Fills a work buffer's borders for a `size`-square block: the row above
/// (127 on the first row), the column to the left (129 on the first
/// column) and the corner, from the unfiltered frame.
func fillBorders(mutating buffer: Array[UInt8], plane: Array[UInt8], stride: Int64, size: Int64, mbx: Int64, mby: Int64) {
    let x0 = mbx * size;
    let y0 = mby * size;
    if mby == 0 {
        for c in -1..<(size + 4) { buffer(workOffset - bps + c) = 127; }
    } else {
        for c in 0..<size { buffer(workOffset - bps + c) = plane((y0 - 1) * stride + x0 + c); }
        if mbx == 0 {
            buffer(workOffset - bps - 1) = 129;
        } else {
            buffer(workOffset - bps - 1) = plane((y0 - 1) * stride + x0 - 1);
        }
    }
    for r in 0..<size {
        if mbx == 0 {
            buffer(workOffset + r * bps - 1) = 129;
        } else {
            buffer(workOffset + r * bps - 1) = plane((y0 + r) * stride + x0 - 1);
        }
    }
}

/// Predicts and reconstructs one macroblock into the frame.
func reconstruct(modes: MacroblockModes, mbx: Int64, mby: Int64, mbW: Int64, coefficients: Pointer[Int16], mutating frame: YuvFrame, mutating work: Array[UInt8], mutating workU: Array[UInt8], mutating workV: Array[UInt8], mutating scratch: Array[Int64]) {
    fillBorders(work, frame.y, frame.yStride, 16, mbx, mby);
    fillBorders(workU, frame.u, frame.uvStride, 8, mbx, mby);
    fillBorders(workV, frame.v, frame.uvStride, 8, mbx, mby);
    if modes.isI4x4 {
        // The four samples above and to the right, for diagonal modes.
        if mby > 0 {
            let above = (mby * 16 - 1) * frame.yStride;
            for c in 0..<4 {
                if mbx >= mbW - 1 {
                    work(workOffset - bps + 16 + c) = frame.y(above + mbx * 16 + 15);
                } else {
                    work(workOffset - bps + 16 + c) = frame.y(above + mbx * 16 + 16 + c);
                }
            }
        }
        // Rightmost blocks below the first row reuse the same four.
        for k in 1..<4 {
            for c in 0..<4 { work(workOffset + (4 * k - 1) * bps + 16 + c) = work(workOffset - bps + 16 + c); }
        }
        for n in 0..<16 {
            let at = workOffset + blockOffsets(n);
            predict4(work, at, modes.modes(n));
            addTransform(coefficients.offset(by: n * 16), work, at, scratch);
        }
    } else {
        predictBlock(work, workOffset, 16, edgeMode(modes.modes(0), mbx, mby));
        for n in 0..<16 { addTransform(coefficients.offset(by: n * 16), work, workOffset + blockOffsets(n), scratch); }
    }
    let uvMode = edgeMode(modes.uvMode, mbx, mby);
    predictBlock(workU, workOffset, 8, uvMode);
    predictBlock(workV, workOffset, 8, uvMode);
    for n in 0..<4 {
        let at = workOffset + (n >> 1) * 4 * bps + (n & 1) * 4;
        addTransform(coefficients.offset(by: (16 + n) * 16), workU, at, scratch);
        addTransform(coefficients.offset(by: (20 + n) * 16), workV, at, scratch);
    }
    copyOut(work, frame.y, frame.yStride, 16, mbx, mby);
    copyOut(workU, frame.u, frame.uvStride, 8, mbx, mby);
    copyOut(workV, frame.v, frame.uvStride, 8, mbx, mby);
}

func copyOut(buffer: Array[UInt8], mutating plane: Array[UInt8], stride: Int64, size: Int64, mbx: Int64, mby: Int64) {
    for r in 0..<size {
        for c in 0..<size { plane((mby * size + r) * stride + mbx * size + c) = buffer(workOffset + r * bps + c); }
    }
}

/// CheckMode: DC prediction without the edges that don't exist.
func edgeMode(mode: Int64, mbx: Int64, mby: Int64) -> Int64 {
    if mode != modeDc { return mode; }
    if mbx == 0 {
        if mby == 0 { return 6; }
        return 5;
    }
    if mby == 0 { return 4; }
    modeDc
}

/// 16×16 luma or 8×8 chroma prediction.
func predictBlock(mutating buffer: Array[UInt8], at: Int64, size: Int64, mode: Int64) {
    var shift: Int64 = 4;
    if size == 16 { shift = 5; }
    if mode == modeVe {
        for r in 0..<size {
            for c in 0..<size { buffer(at + r * bps + c) = buffer(at - bps + c); }
        }
        return;
    }
    if mode == modeHe {
        for r in 0..<size {
            for c in 0..<size { buffer(at + r * bps + c) = buffer(at + r * bps - 1); }
        }
        return;
    }
    if mode == modeTm {
        trueMotion(buffer, at, size);
        return;
    }
    var value: Int64 = 128;
    if mode == modeDc {
        var sum: Int64 = size;
        for i in 0..<size { sum = sum + Int64(from: buffer(at + i * bps - 1)) + Int64(from: buffer(at - bps + i)); }
        value = sum >> shift;
    } else if mode == 4 {
        // No top: the left column only.
        var sum: Int64 = size / 2;
        for i in 0..<size { sum = sum + Int64(from: buffer(at + i * bps - 1)); }
        value = sum >> (shift - 1);
    } else if mode == 5 {
        var sum: Int64 = size / 2;
        for i in 0..<size { sum = sum + Int64(from: buffer(at - bps + i)); }
        value = sum >> (shift - 1);
    }
    for r in 0..<size {
        for c in 0..<size { buffer(at + r * bps + c) = UInt8(truncating: value); }
    }
}

func trueMotion(mutating buffer: Array[UInt8], at: Int64, size: Int64) {
    let corner = Int64(from: buffer(at - bps - 1));
    for r in 0..<size {
        let left = Int64(from: buffer(at + r * bps - 1));
        for c in 0..<size {
            buffer(at + r * bps + c) = clip255(Int64(from: buffer(at - bps + c)) + left - corner);
        }
    }
}

func avg3(a: Int64, b: Int64, c: Int64) -> UInt8 { UInt8(truncating: (a + 2 * b + c + 2) >> 2) }

func avg2(a: Int64, b: Int64) -> UInt8 { UInt8(truncating: (a + b + 1) >> 1) }

/// The ten 4×4 luma predictors (VP8PredLuma4).
func predict4(mutating d: Array[UInt8], at: Int64, mode: Int64) {
    if mode == 1 {
        trueMotion(d, at, 4);
        return;
    }
    // Neighbors: X corner, A-H above (and above right), I-L left.
    let x = Int64(from: d(at - bps - 1));
    let a = Int64(from: d(at - bps));
    let b = Int64(from: d(at - bps + 1));
    let c = Int64(from: d(at - bps + 2));
    let dd = Int64(from: d(at - bps + 3));
    let e = Int64(from: d(at - bps + 4));
    let f = Int64(from: d(at - bps + 5));
    let g = Int64(from: d(at - bps + 6));
    let h = Int64(from: d(at - bps + 7));
    let i = Int64(from: d(at - 1));
    let j = Int64(from: d(at + bps - 1));
    let k = Int64(from: d(at + 2 * bps - 1));
    let l = Int64(from: d(at + 3 * bps - 1));
    if mode == 0 {
        let dc = UInt8(truncating: (a + b + c + dd + i + j + k + l + 4) >> 3);
        for r in 0..<4 { setRow(d, at + r * bps, dc, dc, dc, dc); }
    } else if mode == 2 {
        let p0 = avg3(x, a, b);
        let p1 = avg3(a, b, c);
        let p2 = avg3(b, c, dd);
        let p3 = avg3(c, dd, e);
        for r in 0..<4 { setRow(d, at + r * bps, p0, p1, p2, p3); }
    } else if mode == 3 {
        let r0 = avg3(x, i, j);
        let r1 = avg3(i, j, k);
        let r2 = avg3(j, k, l);
        let r3 = avg3(k, l, l);
        setRow(d, at, r0, r0, r0, r0);
        setRow(d, at + bps, r1, r1, r1, r1);
        setRow(d, at + 2 * bps, r2, r2, r2, r2);
        setRow(d, at + 3 * bps, r3, r3, r3, r3);
    } else if mode == 4 {
        // RD: down-right diagonals from the bottom-left.
        let d0 = avg3(j, k, l);
        let d1 = avg3(i, j, k);
        let d2 = avg3(x, i, j);
        let d3 = avg3(a, x, i);
        let d4 = avg3(b, a, x);
        let d5 = avg3(c, b, a);
        let d6 = avg3(dd, c, b);
        setRow(d, at, d3, d4, d5, d6);
        setRow(d, at + bps, d2, d3, d4, d5);
        setRow(d, at + 2 * bps, d1, d2, d3, d4);
        setRow(d, at + 3 * bps, d0, d1, d2, d3);
    } else if mode == 5 {
        // VR.
        setRow(d, at, avg2(x, a), avg2(a, b), avg2(b, c), avg2(c, dd));
        setRow(d, at + bps, avg3(i, x, a), avg3(x, a, b), avg3(a, b, c), avg3(b, c, dd));
        setRow(d, at + 2 * bps, avg3(j, i, x), avg2(x, a), avg2(a, b), avg2(b, c));
        setRow(d, at + 3 * bps, avg3(k, j, i), avg3(i, x, a), avg3(x, a, b), avg3(a, b, c));
    } else if mode == 6 {
        // LD: down-left diagonals from the top.
        let d0 = avg3(a, b, c);
        let d1 = avg3(b, c, dd);
        let d2 = avg3(c, dd, e);
        let d3 = avg3(dd, e, f);
        let d4 = avg3(e, f, g);
        let d5 = avg3(f, g, h);
        let d6 = avg3(g, h, h);
        setRow(d, at, d0, d1, d2, d3);
        setRow(d, at + bps, d1, d2, d3, d4);
        setRow(d, at + 2 * bps, d2, d3, d4, d5);
        setRow(d, at + 3 * bps, d3, d4, d5, d6);
    } else if mode == 7 {
        // VL.
        setRow(d, at, avg2(a, b), avg2(b, c), avg2(c, dd), avg2(dd, e));
        setRow(d, at + bps, avg3(a, b, c), avg3(b, c, dd), avg3(c, dd, e), avg3(dd, e, f));
        setRow(d, at + 2 * bps, avg2(b, c), avg2(c, dd), avg2(dd, e), avg3(e, f, g));
        setRow(d, at + 3 * bps, avg3(b, c, dd), avg3(c, dd, e), avg3(dd, e, f), avg3(f, g, h));
    } else if mode == 8 {
        // HD.
        setRow(d, at, avg2(i, x), avg3(i, x, a), avg3(x, a, b), avg3(a, b, c));
        setRow(d, at + bps, avg2(j, i), avg3(j, i, x), avg2(i, x), avg3(i, x, a));
        setRow(d, at + 2 * bps, avg2(k, j), avg3(k, j, i), avg2(j, i), avg3(j, i, x));
        setRow(d, at + 3 * bps, avg2(l, k), avg3(l, k, j), avg2(k, j), avg3(k, j, i));
    } else {
        // HU.
        let lb = UInt8(truncating: l);
        setRow(d, at, avg2(i, j), avg3(i, j, k), avg2(j, k), avg3(j, k, l));
        setRow(d, at + bps, avg2(j, k), avg3(j, k, l), avg2(k, l), avg3(k, l, l));
        setRow(d, at + 2 * bps, avg2(k, l), avg3(k, l, l), lb, lb);
        setRow(d, at + 3 * bps, lb, lb, lb, lb);
    }
}

func setRow(mutating d: Array[UInt8], at: Int64, p0: UInt8, p1: UInt8, p2: UInt8, p3: UInt8) {
    d(at) = p0;
    d(at + 1) = p1;
    d(at + 2) = p2;
    d(at + 3) = p3;
}

// Loop filter (dsp/dec.c). Runs over the whole frame in raster order,
// which matches libwebp's row-delayed filtering.

/// Clamps to a signed byte (VP8ksclip1).
func signedClip1(v: Int64) -> Int64 {
    if v < -128 { return -128; }
    if v > 127 { return 127; }
    v
}

/// Clamps to [-16, 15] (VP8ksclip2).
func signedClip2(v: Int64) -> Int64 {
    if v < -16 { return -16; }
    if v > 15 { return 15; }
    v
}

func absolute(v: Int64) -> Int64 {
    if v < 0 { return 0 - v; }
    v
}

func sample(plane: Array[UInt8], at: Int64) -> Int64 { Int64(from: plane(at)) }

/// DoFilter2: adjusts p0 and q0.
func filter2(mutating plane: Array[UInt8], at: Int64, step: Int64) {
    let p1 = sample(plane, at - 2 * step);
    let p0 = sample(plane, at - step);
    let q0 = sample(plane, at);
    let q1 = sample(plane, at + step);
    let a = 3 * (q0 - p0) + signedClip1(p1 - q1);
    let a1 = signedClip2((a + 4) >> 3);
    let a2 = signedClip2((a + 3) >> 3);
    plane(at - step) = clip255(p0 + a2);
    plane(at) = clip255(q0 - a1);
}

/// DoFilter4: adjusts p1, p0, q0 and q1 (inner edges).
func filter4(mutating plane: Array[UInt8], at: Int64, step: Int64) {
    let p1 = sample(plane, at - 2 * step);
    let p0 = sample(plane, at - step);
    let q0 = sample(plane, at);
    let q1 = sample(plane, at + step);
    let a = 3 * (q0 - p0);
    let a1 = signedClip2((a + 4) >> 3);
    let a2 = signedClip2((a + 3) >> 3);
    let a3 = (a1 + 1) >> 1;
    plane(at - 2 * step) = clip255(p1 + a3);
    plane(at - step) = clip255(p0 + a2);
    plane(at) = clip255(q0 - a1);
    plane(at + step) = clip255(q1 - a3);
}

/// DoFilter6: adjusts three samples on each side (macroblock edges).
func filter6(mutating plane: Array[UInt8], at: Int64, step: Int64) {
    let p2 = sample(plane, at - 3 * step);
    let p1 = sample(plane, at - 2 * step);
    let p0 = sample(plane, at - step);
    let q0 = sample(plane, at);
    let q1 = sample(plane, at + step);
    let q2 = sample(plane, at + 2 * step);
    let a = signedClip1(3 * (q0 - p0) + signedClip1(p1 - q1));
    let a1 = (27 * a + 63) >> 7;
    let a2 = (18 * a + 63) >> 7;
    let a3 = (9 * a + 63) >> 7;
    plane(at - 3 * step) = clip255(p2 + a3);
    plane(at - 2 * step) = clip255(p1 + a2);
    plane(at - step) = clip255(p0 + a1);
    plane(at) = clip255(q0 - a1);
    plane(at + step) = clip255(q1 - a2);
    plane(at + 2 * step) = clip255(q2 - a3);
}

/// NeedsFilter: the edge difference is within `t`.
func edgeWithin(plane: Array[UInt8], at: Int64, step: Int64, t: Int64) -> Bool {
    let p1 = sample(plane, at - 2 * step);
    let p0 = sample(plane, at - step);
    let q0 = sample(plane, at);
    let q1 = sample(plane, at + step);
    4 * absolute(p0 - q0) + absolute(p1 - q1) <= t
}

/// NeedsFilter2: the edge and the interior differences are within limits.
func edgeAndInteriorWithin(plane: Array[UInt8], at: Int64, step: Int64, t: Int64, interior: Int64) -> Bool {
    if not edgeWithin(plane, at, step, t) { return false; }
    let p3 = sample(plane, at - 4 * step);
    let p2 = sample(plane, at - 3 * step);
    let p1 = sample(plane, at - 2 * step);
    let p0 = sample(plane, at - step);
    let q0 = sample(plane, at);
    let q1 = sample(plane, at + step);
    let q2 = sample(plane, at + 2 * step);
    let q3 = sample(plane, at + 3 * step);
    absolute(p3 - p2) <= interior and absolute(p2 - p1) <= interior and absolute(p1 - p0) <= interior and absolute(q3 - q2) <= interior and absolute(q2 - q1) <= interior and absolute(q1 - q0) <= interior
}

/// Hev: high edge variance.
func highVariance(plane: Array[UInt8], at: Int64, step: Int64, threshold: Int64) -> Bool {
    let p1 = sample(plane, at - 2 * step);
    let p0 = sample(plane, at - step);
    let q0 = sample(plane, at);
    let q1 = sample(plane, at + step);
    absolute(p1 - p0) > threshold or absolute(q1 - q0) > threshold
}

/// The simple filter along one edge of `count` samples. `step` crosses the
/// edge; `along` moves along it.
func simpleEdge(mutating plane: Array[UInt8], at: Int64, step: Int64, along: Int64, threshold: Int64) {
    let t = 2 * threshold + 1;
    for i in 0..<16 {
        let p = at + i * along;
        if edgeWithin(plane, p, step, t) { filter2(plane, p, step); }
    }
}

/// FilterLoop26 (macroblock edges) and FilterLoop24 (inner edges).
func complexEdge(mutating plane: Array[UInt8], at: Int64, step: Int64, along: Int64, count: Int64, threshold: Int64, f: FilterInfo, inner: Bool) {
    let t = 2 * threshold + 1;
    for i in 0..<count {
        let p = at + i * along;
        if not edgeAndInteriorWithin(plane, p, step, t, f.interior) { continue; }
        if highVariance(plane, p, step, f.hevThreshold) {
            filter2(plane, p, step);
        } else if inner {
            filter4(plane, p, step);
        } else {
            filter6(plane, p, step);
        }
    }
}

/// DoFilter for every macroblock.
func loopFilter(mutating frame: YuvFrame, simple: Bool, filters: Array[FilterInfo], filterAt: Array[Int64], innerAt: Array[Bool], mbW: Int64, mbH: Int64) {
    let ys = frame.yStride;
    let uvs = frame.uvStride;
    for mby in 0..<mbH {
        for mbx in 0..<mbW {
            let index = mby * mbW + mbx;
            let f = filters(filterAt(index));
            let limit = f.limit;
            if limit == 0 { continue; }
            let inner = innerAt(index);
            let y = mby * 16 * ys + mbx * 16;
            if simple {
                if mbx > 0 { simpleEdge(frame.y, y, 1, ys, limit + 4); }
                if inner {
                    for k in 1..<4 { simpleEdge(frame.y, y + 4 * k, 1, ys, limit); }
                }
                if mby > 0 { simpleEdge(frame.y, y, ys, 1, limit + 4); }
                if inner {
                    for k in 1..<4 { simpleEdge(frame.y, y + 4 * k * ys, ys, 1, limit); }
                }
                continue;
            }
            let uv = mby * 8 * uvs + mbx * 8;
            if mbx > 0 {
                complexEdge(frame.y, y, 1, ys, 16, limit + 4, f, false);
                complexEdge(frame.u, uv, 1, uvs, 8, limit + 4, f, false);
                complexEdge(frame.v, uv, 1, uvs, 8, limit + 4, f, false);
            }
            if inner {
                for k in 1..<4 { complexEdge(frame.y, y + 4 * k, 1, ys, 16, limit, f, true); }
                complexEdge(frame.u, uv + 4, 1, uvs, 8, limit, f, true);
                complexEdge(frame.v, uv + 4, 1, uvs, 8, limit, f, true);
            }
            if mby > 0 {
                complexEdge(frame.y, y, ys, 1, 16, limit + 4, f, false);
                complexEdge(frame.u, uv, uvs, 1, 8, limit + 4, f, false);
                complexEdge(frame.v, uv, uvs, 1, 8, limit + 4, f, false);
            }
            if inner {
                for k in 1..<4 { complexEdge(frame.y, y + 4 * k * ys, ys, 1, 16, limit, f, true); }
                complexEdge(frame.u, uv + 4 * uvs, uvs, 1, 8, limit, f, true);
                complexEdge(frame.v, uv + 4 * uvs, uvs, 1, 8, limit, f, true);
            }
        }
    }
}
