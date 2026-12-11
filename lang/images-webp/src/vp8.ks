module images.webp

// VP8, WebP's lossy format (RFC 6386 key frames). Each step transcribes
// libwebp's decoder (src/dec/vp8_dec.c, tree_dec.c, frame_dec.c and
// src/dsp/dec.c) so the output matches it sample for sample, including
// libwebp's boolean decoder.

/// libwebp's boolean entropy decoder. `range` is stored minus one.
struct BoolReader {
    let data: Array[UInt8];
    var position: Int64;
    let end: Int64;
    var value: Int64;
    var bits: Int64;
    var range: Int64;
    var eof: Bool;

    init(data data: Array[UInt8], position position: Int64, end end: Int64) {
        self.data = data;
        self.position = position;
        self.end = end;
        self.value = 0;
        self.bits = -8;
        self.range = 254;
        self.eof = false;
        self.load();
    }

    /// VP8LoadFinalBytes: one byte at a time, then one zero byte at the end.
    mutating func load() {
        if self.position < self.end {
            self.bits = self.bits + 8;
            self.value = Int64(from: self.data(self.position)) | (self.value << 8);
            self.position = self.position + 1;
        } else if not self.eof {
            self.value = self.value << 8;
            self.bits = self.bits + 8;
            self.eof = true;
        } else {
            self.bits = 0;
        }
    }

    mutating func bit(probability: Int64) -> Int64 {
        var range = self.range;
        if self.bits < 0 { self.load(); }
        let pos = self.bits;
        let split = (range * probability) >> 8;
        var result: Int64 = 0;
        if (self.value >> pos) > split {
            range = range - split;
            self.value = self.value - ((split + 1) << pos);
            result = 1;
        } else {
            range = split + 1;
        }
        // Renormalize so the range is at least 128.
        var shift: Int64 = 0;
        while (range << shift) < 128 { shift = shift + 1; }
        self.range = (range << shift) - 1;
        self.bits = self.bits - shift;
        result
    }

    /// VP8GetSigned: `v` with a sign read at probability one half, using
    /// libwebp's one-bit shortcut.
    mutating func signed(v: Int64) -> Int64 {
        if self.bits < 0 { self.load(); }
        let pos = self.bits;
        let split = self.range >> 1;
        let negative = (self.value >> pos) > split;
        self.bits = self.bits - 1;
        if negative {
            self.range = (self.range - 1) | 1;
            self.value = self.value - ((split + 1) << pos);
            return 0 - v;
        }
        self.range = self.range | 1;
        v
    }

    mutating func literal(n: Int64) -> Int64 {
        var v: Int64 = 0;
        var i = n;
        while i > 0 {
            i = i - 1;
            v = v | (self.bit(128) << i);
        }
        v
    }

    /// A magnitude then a sign bit.
    mutating func signedLiteral(n: Int64) -> Int64 {
        let v = self.literal(n);
        if self.bit(128) == 1 { return 0 - v; }
        v
    }

    mutating func flag() -> Bool { self.bit(128) == 1 }
}

/// Coefficient bands by position (with a sentinel for position 16).
let bands: Array[Int64] = [0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0];
/// Coefficient scan order within a 4×4 block.
let scan4: Array[Int64] = [0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15];
let cat3: Array[Int64] = [173, 148, 140];
let cat4: Array[Int64] = [176, 155, 140, 135];
let cat5: Array[Int64] = [180, 157, 141, 134, 130];
let cat6: Array[Int64] = [254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129];

/// Per-segment dequantization factors.
struct Quant {
    let y1Dc: Int64;
    let y1Ac: Int64;
    let y2Dc: Int64;
    let y2Ac: Int64;
    let uvDc: Int64;
    let uvAc: Int64;
}

/// Loop filter settings for one macroblock.
struct FilterInfo {
    /// libwebp's f_limit: inner edges use it, macroblock edges add 4.
    /// 0 turns filtering off.
    let limit: Int64;
    /// The interior limit (libwebp's f_ilevel).
    let interior: Int64;
    let hevThreshold: Int64;
}

/// The header fields that shape decoding.
struct FrameHeader {
    var segmentsOn: Bool;
    var updateMap: Bool;
    var absoluteDelta: Bool;
    var segmentQuant: Array[Int64];
    var segmentFilter: Array[Int64];
    var segmentProbabilities: Array[Int64];
    var simpleFilter: Bool;
    var filterLevel: Int64;
    var sharpness: Int64;
    var useDeltas: Bool;
    var referenceDeltas: Array[Int64];
    var modeDeltas: Array[Int64];
}

/// A decoded frame as padded Y, U and V planes.
struct YuvFrame {
    let width: Int64;
    let height: Int64;
    let yStride: Int64;
    let uvStride: Int64;
    var y: Array[UInt8];
    var u: Array[UInt8];
    var v: Array[UInt8];
}

func clip(v: Int64, limit: Int64) -> Int64 {
    if v < 0 { return 0; }
    if v > limit { return limit; }
    v
}

/// Decodes a VP8 key frame in `data[start..<start + size]`.
func decodeLossy(data: Array[UInt8], start: Int64, size: Int64) -> Result[YuvFrame, String] {
    if size < 10 { return .Err("short VP8 frame"); }
    let tag = Int64(from: data(start)) | (Int64(from: data(start + 1)) << 8) | (Int64(from: data(start + 2)) << 16);
    if (tag & 1) != 0 { return .Err("VP8 data is not a key frame"); }
    if ((tag >> 1) & 7) > 3 { return .Err("bad VP8 profile"); }
    if ((tag >> 4) & 1) == 0 { return .Err("VP8 frame is not shown"); }
    let firstSize = tag >> 5;
    if data(start + 3) != 0x9D or data(start + 4) != 0x01 or data(start + 5) != 0x2A { return .Err("missing VP8 start code"); }
    let width = (Int64(from: data(start + 6)) | (Int64(from: data(start + 7)) << 8)) & 0x3FFF;
    let height = (Int64(from: data(start + 8)) | (Int64(from: data(start + 9)) << 8)) & 0x3FFF;
    if width == 0 or height == 0 { return .Err("zero VP8 size"); }
    let firstStart = start + 10;
    let end = start + size;
    if firstStart + firstSize > end { return .Err("VP8 partition runs past the data"); }
    var br = BoolReader(data: data, position: firstStart, end: firstStart + firstSize);
    let _ = br.flag();  // color space
    let _ = br.flag();  // clamping type
    var header = FrameHeader(segmentsOn: false, updateMap: false, absoluteDelta: true, segmentQuant: [0, 0, 0, 0], segmentFilter: [0, 0, 0, 0], segmentProbabilities: [255, 255, 255], simpleFilter: false, filterLevel: 0, sharpness: 0, useDeltas: false, referenceDeltas: [0, 0, 0, 0], modeDeltas: [0, 0, 0, 0]);
    readSegmentHeader(br, header);
    readFilterHeader(br, header);

    // Token partitions: sizes (3 bytes each, all but the last), then data.
    let partitionCount = 1 << br.literal(2);
    var at = firstStart + firstSize;
    if at + 3 * (partitionCount - 1) > end { return .Err("VP8 partition sizes run past the data"); }
    var partStart = at + 3 * (partitionCount - 1);
    var partitions: [BoolReader] = [];
    for p in 0..<partitionCount {
        var partSize = end - partStart;
        if p < partitionCount - 1 {
            partSize = Int64(from: data(at)) | (Int64(from: data(at + 1)) << 8) | (Int64(from: data(at + 2)) << 16);
            if partSize > end - partStart { partSize = end - partStart; }
            at = at + 3;
        }
        partitions.append(BoolReader(data: data, position: partStart, end: partStart + partSize));
        partStart = partStart + partSize;
    }
    let quant = readQuant(br, header);
    let _ = br.flag();  // refresh entropy probabilities: one frame, so unused
    var probabilities = Array[Int64](repeating: 0, count: 1056);
    for i in 0..<1056 {
        if br.bit(coeffsUpdateProba(i)) == 1 {
            probabilities(i) = br.literal(8);
        } else {
            probabilities(i) = coeffsProba0(i);
        }
    }
    var skipProbability: Int64 = -1;
    if br.flag() { skipProbability = br.literal(8); }
    let filters = filterStrengths(header);
    decodeMacroblocks(br, partitions, header, quant, probabilities, skipProbability, filters, width, height)
}

func readSegmentHeader(mutating br: BoolReader, mutating header: FrameHeader) {
    header.segmentsOn = br.flag();
    if not header.segmentsOn { return; }
    header.updateMap = br.flag();
    if br.flag() {
        header.absoluteDelta = br.flag();
        for s in 0..<4 {
            header.segmentQuant(s) = 0;
            if br.flag() { header.segmentQuant(s) = br.signedLiteral(7); }
        }
        for s in 0..<4 {
            header.segmentFilter(s) = 0;
            if br.flag() { header.segmentFilter(s) = br.signedLiteral(6); }
        }
    }
    if header.updateMap {
        for s in 0..<3 {
            header.segmentProbabilities(s) = 255;
            if br.flag() { header.segmentProbabilities(s) = br.literal(8); }
        }
    }
}

func readFilterHeader(mutating br: BoolReader, mutating header: FrameHeader) {
    header.simpleFilter = br.flag();
    header.filterLevel = br.literal(6);
    header.sharpness = br.literal(3);
    header.useDeltas = br.flag();
    if header.useDeltas and br.flag() {
        for i in 0..<4 {
            if br.flag() { header.referenceDeltas(i) = br.signedLiteral(6); }
        }
        for i in 0..<4 {
            if br.flag() { header.modeDeltas(i) = br.signedLiteral(6); }
        }
    }
}

/// VP8ParseQuant: dequantization factors for each of the four segments.
func readQuant(mutating br: BoolReader, header: FrameHeader) -> Array[Quant] {
    let base = br.literal(7);
    var deltas: [Int64] = [];
    for _ in 0..<5 {
        var d: Int64 = 0;
        if br.flag() { d = br.signedLiteral(4); }
        deltas.append(d);
    }
    var out: [Quant] = [];
    for s in 0..<4 {
        var q = base;
        if header.segmentsOn {
            q = header.segmentQuant(s);
            if not header.absoluteDelta { q = q + base; }
        }
        var y2Ac = (acTable(clip(q + deltas(2), 127)) * 101581) >> 16;
        if y2Ac < 8 { y2Ac = 8; }
        out.append(Quant(y1Dc: dcTable(clip(q + deltas(0), 127)), y1Ac: acTable(clip(q, 127)), y2Dc: dcTable(clip(q + deltas(1), 127)) * 2, y2Ac: y2Ac, uvDc: dcTable(clip(q + deltas(3), 117)), uvAc: acTable(clip(q + deltas(4), 127))));
    }
    out
}

/// PrecomputeFilterStrengths: per segment, for 16×16 (0) and 4×4 (1)
/// macroblocks. A limit of 0 means no filtering.
func filterStrengths(header: FrameHeader) -> Array[FilterInfo] {
    var out: [FilterInfo] = [];
    for s in 0..<4 {
        var base = header.filterLevel;
        if header.segmentsOn {
            base = header.segmentFilter(s);
            if not header.absoluteDelta { base = base + header.filterLevel; }
        }
        for i4x4 in 0..<2 {
            var level = base;
            if header.useDeltas {
                level = level + header.referenceDeltas(0);
                if i4x4 == 1 { level = level + header.modeDeltas(0); }
            }
            level = clip(level, 63);
            if level == 0 or header.filterLevel == 0 {
                out.append(FilterInfo(limit: 0, interior: 0, hevThreshold: 0));
                continue;
            }
            var inner = level;
            if header.sharpness > 0 {
                if header.sharpness > 4 { inner = inner >> 2; } else { inner = inner >> 1; }
                if inner > 9 - header.sharpness { inner = 9 - header.sharpness; }
            }
            if inner < 1 { inner = 1; }
            var hev: Int64 = 0;
            if level >= 15 { hev = 1; }
            if level >= 40 { hev = 2; }
            out.append(FilterInfo(limit: 2 * level + inner, interior: inner, hevThreshold: hev));
        }
    }
    out
}
