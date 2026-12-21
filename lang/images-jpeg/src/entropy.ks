module images.jpeg

import images.(ImageMetadata)

// Huffman entropy coding and marker writing for the encoder: baseline
// (jchuff.c) with the standard or optimized tables, and progressive
// (jcphuff.c) with libjpeg's default scan script (jcparam.c
// jpeg_simple_progression) and optimized tables per scan. Markers follow
// jcmarker.c's order.

/// Huffman table contents as stored in a DHT segment.
struct HuffmanSpec {
    /// Codes of each length, 1...16 (index 0 unused).
    let bits: Array[Int64];
    let values: Array[Int64];
}

let stdDcLuminance: HuffmanSpec = HuffmanSpec(bits: [0, 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0], values: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]);
let stdDcChrominance: HuffmanSpec = HuffmanSpec(bits: [0, 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0], values: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]);
let stdAcLuminance: HuffmanSpec = HuffmanSpec(bits: [0, 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d], values: [
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
    0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
    0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
    0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
    0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
    0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
    0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
    0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
    0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
    0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
    0xf9, 0xfa
]);
let stdAcChrominance: HuffmanSpec = HuffmanSpec(bits: [0, 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77], values: [
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
    0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
    0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
    0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
    0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
    0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
    0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
    0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
    0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
    0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
    0xf9, 0xfa
]);

/// Code and length per symbol (jpeg_make_c_derived_tbl); length 0 means
/// the symbol has no code.
struct HuffmanCodes {
    let codes: Array[Int64];
    let sizes: Array[Int64];

    init(spec spec: HuffmanSpec) {
        var codes = Array[Int64](repeating: 0, count: 256);
        var sizes = Array[Int64](repeating: 0, count: 256);
        var code: Int64 = 0;
        var k: Int64 = 0;
        for length in 1..<17 {
            for _ in 0..<spec.bits(length) {
                let symbol = spec.values(k);
                codes(symbol) = code;
                sizes(symbol) = length;
                code = code + 1;
                k = k + 1;
            }
            code = code << 1;
        }
        self.codes = codes;
        self.sizes = sizes;
    }
}

/// jpeg_gen_optimal_table: a length-limited Huffman table for symbol
/// counts `counts` (256 entries), tie-breaking exactly as libjpeg does.
func optimalTable(counts: Array[Int64]) -> HuffmanSpec {
    var freq = Array[Int64](repeating: 0, count: 257);
    for i in 0..<256 { freq(i) = counts(i); }
    freq(256) = 1;
    var bits = Array[Int64](repeating: 0, count: 33);
    var codeSize = Array[Int64](repeating: 0, count: 257);
    var others = Array[Int64](repeating: -1, count: 257);
    var nonzero = Array[Int64](repeating: 0, count: 257);
    var n: Int64 = 0;
    for i in 0..<257 {
        if freq(i) != 0 {
            nonzero(n) = i;
            freq(n) = freq(i);
            n = n + 1;
        }
    }
    loop {
        var c1: Int64 = -1;
        var c2: Int64 = -1;
        var v: Int64 = 1000000000;
        var v2: Int64 = 1000000000;
        for i in 0..<n {
            if freq(i) <= v2 {
                if freq(i) <= v {
                    c2 = c1;
                    v2 = v;
                    v = freq(i);
                    c1 = i;
                } else {
                    v2 = freq(i);
                    c2 = i;
                }
            }
        }
        if c2 < 0 { break; }
        freq(c1) = freq(c1) + freq(c2);
        freq(c2) = 1000000001;
        codeSize(c1) = codeSize(c1) + 1;
        while others(c1) >= 0 {
            c1 = others(c1);
            codeSize(c1) = codeSize(c1) + 1;
        }
        others(c1) = c2;
        codeSize(c2) = codeSize(c2) + 1;
        while others(c2) >= 0 {
            c2 = others(c2);
            codeSize(c2) = codeSize(c2) + 1;
        }
    }
    for i in 0..<n { bits(codeSize(i)) = bits(codeSize(i)) + 1; }
    var position = Array[Int64](repeating: 0, count: 33);
    var p: Int64 = 0;
    for i in 1..<33 {
        position(i) = p;
        p = p + bits(i);
    }
    // Fold codes longer than 16 bits (T.81 K.3).
    var i: Int64 = 32;
    while i > 16 {
        while bits(i) > 0 {
            var j = i - 2;
            while bits(j) == 0 { j = j - 1; }
            bits(i) = bits(i) - 2;
            bits(i - 1) = bits(i - 1) + 1;
            bits(j + 1) = bits(j + 1) + 2;
            bits(j) = bits(j) - 1;
        }
        i = i - 1;
    }
    while bits(i) == 0 { i = i - 1; }
    bits(i) = bits(i) - 1;
    var values = Array[Int64](repeating: 0, count: n - 1);
    for k in 0..<(n - 1) {
        values(position(codeSize(k))) = nonzero(k);
        position(codeSize(k)) = position(codeSize(k)) + 1;
    }
    var outBits = Array[Int64](repeating: 0, count: 17);
    for k in 0..<17 { outBits(k) = bits(k); }
    HuffmanSpec(bits: outBits, values: values)
}

/// The number of bits in `value`'s magnitude (JPEG_NBITS).
func magnitudeBits(value: Int64) -> Int64 {
    var v = value;
    if v < 0 { v = 0 - v; }
    var n: Int64 = 0;
    while v != 0 {
        n = n + 1;
        v = v >> 1;
    }
    n
}

/// Writes entropy-coded bits with 0xFF stuffing, or only counts symbols
/// when `gathering`.
struct EntropyWriter {
    var out: Array[UInt8];
    var buffer: Int64;
    var count: Int64;
    var gathering: Bool;
    /// Codes by table slot: DC 0 and 1, then AC 0 and 1.
    var tables: Array[HuffmanCodes];
    /// Symbol counts by the same slots, 256 each.
    var counts: Array[Int64];

    init(gathering gathering: Bool, tables tables: Array[HuffmanCodes]) {
        self.out = [];
        self.buffer = 0;
        self.count = 0;
        self.gathering = gathering;
        self.tables = tables;
        self.counts = Array[Int64](repeating: 0, count: 4 * 256);
    }

    mutating func bits(value: Int64, size: Int64) {
        if self.gathering { return; }
        self.buffer = ((self.buffer << size) | (value & ((1 << size) - 1))) & 0xFFFFFFFF;
        self.count = self.count + size;
        while self.count >= 8 {
            let byte = UInt8(truncating: self.buffer >> (self.count - 8));
            self.out.append(byte);
            if byte == 0xFF { self.out.append(0); }
            self.count = self.count - 8;
        }
    }

    mutating func symbol(slot: Int64, value: Int64) {
        if self.gathering {
            self.counts(slot * 256 + value) = self.counts(slot * 256 + value) + 1;
            return;
        }
        let table = self.tables(slot);
        self.bits(table.codes(value), table.sizes(value));
    }

    /// Pads the last byte with 1 bits.
    mutating func flush() {
        self.bits(0x7F, 7);
        self.buffer = 0;
        self.count = 0;
    }
}

/// Table slots in `EntropyWriter`.
func dcSlot(table: Int64) -> Int64 { table }
func acSlot(table: Int64) -> Int64 { 2 + table }

/// A scan's blocks in coding order, as (component, coefficient offset)
/// pairs: MCU order when interleaved, raster order over the real blocks
/// when not.
func scanOrder(components: Array[EncoderComponent], scan: Array[Int64]) -> Array[Int64] {
    var order: [Int64] = [];
    if scan.count == 1 {
        let ci = scan(0);
        let c = components(ci);
        for by in 0..<c.heightInBlocks {
            for bx in 0..<c.widthInBlocks {
                order.append(ci);
                order.append((by * c.blocksPerLine + bx) * 64);
            }
        }
        return order;
    }
    let first = components(scan(0));
    let mcusPerRow = first.blocksPerLine / first.h;
    let mcuRows = first.blocksPerColumn / first.v;
    for my in 0..<mcuRows {
        for mx in 0..<mcusPerRow {
            for ci in scan {
                let c = components(ci);
                for y in 0..<c.v {
                    for x in 0..<c.h {
                        order.append(ci);
                        order.append(((my * c.v + y) * c.blocksPerLine + mx * c.h + x) * 64);
                    }
                }
            }
        }
    }
    order
}

func tableOf(c: EncoderComponent) -> Int64 { c.quantTable }

/// encode_one_block (or htest_one_block when gathering).
func encodeBaselineBlock(mutating w: EntropyWriter, coefficients: Array[Int64], at: Int64, mutating lastDc: Int64, table: Int64) {
    let dc = coefficients(at);
    let diff = dc - lastDc;
    lastDc = dc;
    let dcBits = magnitudeBits(diff);
    w.symbol(dcSlot(table), dcBits);
    if dcBits > 0 {
        var value = diff;
        if diff < 0 { value = diff - 1; }
        w.bits(value, dcBits);
    }
    var run: Int64 = 0;
    for k in 1..<64 {
        let coefficient = coefficients(at + zigzag(k));
        if coefficient == 0 {
            run = run + 1;
            continue;
        }
        while run > 15 {
            w.symbol(acSlot(table), 0xF0);
            run = run - 16;
        }
        let size = magnitudeBits(coefficient);
        w.symbol(acSlot(table), (run << 4) + size);
        var value = coefficient;
        if coefficient < 0 { value = coefficient - 1; }
        w.bits(value, size);
        run = 0;
    }
    if run > 0 { w.symbol(acSlot(table), 0); }
}

func runBaseline(mutating w: EntropyWriter, components: Array[EncoderComponent], order: Array[Int64]) {
    var lastDc = [0, 0, 0];
    var i: Int64 = 0;
    while i < order.count {
        let ci = order(i);
        var last = lastDc(ci);
        encodeBaselineBlock(w, components(ci).coefficients, order(i + 1), last, tableOf(components(ci)));
        lastDc(ci) = last;
        i = i + 2;
    }
    w.flush();
}

/// The single sequential scan, with standard or optimized tables.
func writeBaselineScan(mutating out: Array[UInt8], components: Array[EncoderComponent], optimize: Bool) {
    var scan: [Int64] = [];
    for ci in 0..<components.count { scan.append(ci); }
    let order = scanOrder(components, scan);
    var specs = [stdDcLuminance, stdDcChrominance, stdAcLuminance, stdAcChrominance];
    if optimize {
        var gather = EntropyWriter(gathering: true, tables: []);
        runBaseline(gather, components, order);
        for slot in 0..<4 {
            var used = false;
            for c in components {
                if c.quantTable == slot % 2 { used = true; }
            }
            if used { specs(slot) = optimalTable(slotCounts(gather.counts, slot)); }
        }
    }
    var written = [false, false, false, false];
    for c in components {
        let t = tableOf(c);
        if not written(dcSlot(t)) {
            writeHuffmanTable(out, 0, t, specs(dcSlot(t)));
            written(dcSlot(t)) = true;
        }
        if not written(acSlot(t)) {
            writeHuffmanTable(out, 1, t, specs(acSlot(t)));
            written(acSlot(t)) = true;
        }
    }
    var tables: [HuffmanCodes] = [];
    for spec in specs { tables.append(HuffmanCodes(spec: spec)); }
    writeScanHeader(out, components, scan, 0, 63, 0, 0, false);
    var w = EntropyWriter(gathering: false, tables: tables);
    runBaseline(w, components, order);
    out.append(contentsOf: w.out);
}

func slotCounts(counts: Array[Int64], slot: Int64) -> Array[Int64] {
    var out = Array[Int64](repeating: 0, count: 256);
    for i in 0..<256 { out(i) = counts(slot * 256 + i); }
    out
}

// Progressive coding (jcphuff.c).

/// One scan of a progressive script.
struct ProgressiveScan {
    let components: Array[Int64];
    let start: Int64;
    let end: Int64;
    let high: Int64;
    let low: Int64;
}

/// jpeg_simple_progression's script.
func progressionScript(count: Int64) -> Array[ProgressiveScan] {
    var all: [Int64] = [];
    for ci in 0..<count { all.append(ci); }
    if count == 3 {
        return [
            ProgressiveScan(components: all, start: 0, end: 0, high: 0, low: 1),
            ProgressiveScan(components: [0], start: 1, end: 5, high: 0, low: 2),
            ProgressiveScan(components: [2], start: 1, end: 63, high: 0, low: 1),
            ProgressiveScan(components: [1], start: 1, end: 63, high: 0, low: 1),
            ProgressiveScan(components: [0], start: 6, end: 63, high: 0, low: 2),
            ProgressiveScan(components: [0], start: 1, end: 63, high: 2, low: 1),
            ProgressiveScan(components: all, start: 0, end: 0, high: 1, low: 0),
            ProgressiveScan(components: [2], start: 1, end: 63, high: 1, low: 0),
            ProgressiveScan(components: [1], start: 1, end: 63, high: 1, low: 0),
            ProgressiveScan(components: [0], start: 1, end: 63, high: 1, low: 0)
        ];
    }
    var script: [ProgressiveScan] = [ProgressiveScan(components: all, start: 0, end: 0, high: 0, low: 1)];
    for ci in 0..<count { script.append(ProgressiveScan(components: [ci], start: 1, end: 5, high: 0, low: 2)); }
    for ci in 0..<count { script.append(ProgressiveScan(components: [ci], start: 6, end: 63, high: 0, low: 2)); }
    for ci in 0..<count { script.append(ProgressiveScan(components: [ci], start: 1, end: 63, high: 2, low: 1)); }
    script.append(ProgressiveScan(components: all, start: 0, end: 0, high: 1, low: 0));
    for ci in 0..<count { script.append(ProgressiveScan(components: [ci], start: 1, end: 63, high: 1, low: 0)); }
    script
}

/// The EOB run and correction bits a progressive AC scan carries
/// between blocks.
struct RefinementState {
    var eobRun: Int64;
    /// Correction bits: the first `pending` go with the EOB run.
    var corrections: Array[Int64];
    var pending: Int64;
}

/// emit_eobrun.
func emitEobRun(mutating w: EntropyWriter, mutating s: RefinementState, slot: Int64) {
    if s.eobRun == 0 { return; }
    let n = magnitudeBits(s.eobRun) - 1;
    w.symbol(slot, n << 4);
    if n > 0 { w.bits(s.eobRun, n); }
    s.eobRun = 0;
    for k in 0..<s.pending { w.bits(s.corrections(k), 1); }
    s.pending = 0;
}

/// Arithmetic shift for DC; magnitude shift for AC (rounds toward zero).
func shiftedMagnitude(value: Int64, low: Int64) -> Int64 {
    if value < 0 { return (0 - value) >> low; }
    value >> low
}

func runProgressiveScan(mutating w: EntropyWriter, components: Array[EncoderComponent], scan: ProgressiveScan, order: Array[Int64]) {
    var lastDc = [0, 0, 0];
    var s = RefinementState(eobRun: 0, corrections: Array[Int64](repeating: 0, count: 1100), pending: 0);
    var absolute = Array[Int64](repeating: 0, count: 64);
    var i: Int64 = 0;
    while i < order.count {
        let ci = order(i);
        let c = components(ci);
        let at = order(i + 1);
        i = i + 2;
        let coefficients = c.coefficients;
        if scan.start == 0 {
            if scan.high == 0 {
                let value = coefficients(at) >> scan.low;
                let diff = value - lastDc(ci);
                lastDc(ci) = value;
                let size = magnitudeBits(diff);
                w.symbol(dcSlot(c.quantTable), size);
                if size > 0 {
                    var bitsValue = diff;
                    if diff < 0 { bitsValue = diff - 1; }
                    w.bits(bitsValue, size);
                }
            } else {
                w.bits((coefficients(at) >> scan.low) & 1, 1);
            }
            continue;
        }
        let slot = acSlot(c.quantTable);
        if scan.high == 0 {
            // encode_mcu_AC_first.
            var run: Int64 = 0;
            for k in scan.start..<(scan.end + 1) {
                let coefficient = coefficients(at + zigzag(k));
                let magnitude = shiftedMagnitude(coefficient, scan.low);
                if magnitude == 0 {
                    run = run + 1;
                    continue;
                }
                emitEobRun(w, s, slot);
                while run > 15 {
                    w.symbol(slot, 0xF0);
                    run = run - 16;
                }
                let size = magnitudeBits(magnitude);
                w.symbol(slot, (run << 4) + size);
                var value = magnitude;
                if coefficient < 0 { value = !magnitude; }
                w.bits(value, size);
                run = 0;
            }
            if run > 0 {
                s.eobRun = s.eobRun + 1;
                if s.eobRun == 0x7FFF { emitEobRun(w, s, slot); }
            }
            continue;
        }
        // encode_mcu_AC_refine.
        var eob: Int64 = 0;
        for k in scan.start..<(scan.end + 1) {
            let magnitude = shiftedMagnitude(coefficients(at + zigzag(k)), scan.low);
            absolute(k) = magnitude;
            if magnitude == 1 { eob = k; }
        }
        var run: Int64 = 0;
        var brStart = s.pending;
        var br: Int64 = 0;
        for k in scan.start..<(scan.end + 1) {
            let magnitude = absolute(k);
            if magnitude == 0 {
                run = run + 1;
                continue;
            }
            while run > 15 and k <= eob {
                emitEobRun(w, s, slot);
                w.symbol(slot, 0xF0);
                run = run - 16;
                for b in 0..<br { w.bits(s.corrections(brStart + b), 1); }
                brStart = 0;
                br = 0;
            }
            if magnitude > 1 {
                s.corrections(brStart + br) = magnitude & 1;
                br = br + 1;
                continue;
            }
            emitEobRun(w, s, slot);
            w.symbol(slot, (run << 4) + 1);
            var sign: Int64 = 1;
            if coefficients(at + zigzag(k)) < 0 { sign = 0; }
            w.bits(sign, 1);
            for b in 0..<br { w.bits(s.corrections(brStart + b), 1); }
            brStart = 0;
            br = 0;
            run = 0;
        }
        if run > 0 or br > 0 {
            s.eobRun = s.eobRun + 1;
            s.pending = s.pending + br;
            if s.eobRun == 0x7FFF or s.pending > 1000 - 64 + 1 { emitEobRun(w, s, slot); }
        }
    }
    if scan.start != 0 { emitEobRun(w, s, acSlot(components(scan.components(0)).quantTable)); }
    w.flush();
}

/// Every scan of the default progressive script, each with tables
/// optimized for it.
func writeProgressiveScans(mutating out: Array[UInt8], components: Array[EncoderComponent]) {
    for scan in progressionScript(components.count) {
        let order = scanOrder(components, scan.components);
        var gather = EntropyWriter(gathering: true, tables: []);
        runProgressiveScan(gather, components, scan, order);
        var specs = [stdDcLuminance, stdDcChrominance, stdAcLuminance, stdAcChrominance];
        var written = [false, false, false, false];
        let refiningDc = scan.start == 0 and scan.high != 0;
        if not refiningDc {
            for ci in scan.components {
                let t = components(ci).quantTable;
                var slot = acSlot(t);
                if scan.start == 0 { slot = dcSlot(t); }
                if written(slot) { continue; }
                specs(slot) = optimalTable(slotCounts(gather.counts, slot));
                var kind: Int64 = 1;
                if scan.start == 0 { kind = 0; }
                writeHuffmanTable(out, kind, t, specs(slot));
                written(slot) = true;
            }
        }
        var tables: [HuffmanCodes] = [];
        for spec in specs { tables.append(HuffmanCodes(spec: spec)); }
        writeScanHeader(out, components, scan.components, scan.start, scan.end, scan.high, scan.low, true);
        var w = EntropyWriter(gathering: false, tables: tables);
        runProgressiveScan(w, components, scan, order);
        out.append(contentsOf: w.out);
    }
}

// Markers (jcmarker.c).

func appendUInt16(mutating out: Array[UInt8], value: Int64) {
    out.append(UInt8(truncating: value >> 8));
    out.append(UInt8(truncating: value));
}

func appendMarker(mutating out: Array[UInt8], marker: Int64, length: Int64) {
    out.append(0xFF);
    out.append(UInt8(truncating: marker));
    appendUInt16(out, length);
}

func appendText(mutating out: Array[UInt8], text: String) {
    for b in text.bytes { out.append(b); }
}

/// APP0 JFIF 1.01 with a 1:1 aspect ratio and no thumbnail.
func writeJfif(mutating out: Array[UInt8]) {
    appendMarker(out, 0xE0, 16);
    appendText(out, "JFIF");
    for b in [0, 1, 1, 0, 0, 1, 0, 1, 0, 0] { out.append(UInt8(truncating: b)); }
}

/// EXIF (APP1), XMP (APP1) and ICC (APP2, split into numbered chunks).
func writeMetadata(mutating out: Array[UInt8], metadata: ImageMetadata) {
    if let .Some(exif) = metadata.exif {
        appendMarker(out, 0xE1, 2 + 6 + exif.count);
        appendText(out, "Exif");
        out.append(0);
        out.append(0);
        out.append(contentsOf: exif);
    }
    if let .Some(xmp) = metadata.xmp {
        let header = "http://ns.adobe.com/xap/1.0/";
        appendMarker(out, 0xE1, 2 + header.bytes.count + 1 + xmp.bytes.count);
        appendText(out, header);
        out.append(0);
        appendText(out, xmp);
    }
    if let .Some(icc) = metadata.iccProfile {
        let chunkSize: Int64 = 65519;
        let chunks = ceilDivide(icc.count, chunkSize);
        for k in 0..<chunks {
            let start = k * chunkSize;
            var end = start + chunkSize;
            if end > icc.count { end = icc.count; }
            appendMarker(out, 0xE2, 2 + 14 + end - start);
            appendText(out, "ICC_PROFILE");
            out.append(0);
            out.append(UInt8(truncating: k + 1));
            out.append(UInt8(truncating: chunks));
            for i in start..<end { out.append(icc(i)); }
        }
    }
}

/// DQT with 8-bit entries in zigzag order.
func writeQuantTable(mutating out: Array[UInt8], index: Int64, table: Array[Int64]) {
    appendMarker(out, 0xDB, 67);
    out.append(UInt8(truncating: index));
    for k in 0..<64 { out.append(UInt8(truncating: table(zigzag(k)))); }
}

func writeFrameHeader(mutating out: Array[UInt8], marker: Int64, width: Int64, height: Int64, components: Array[EncoderComponent]) {
    appendMarker(out, marker, 8 + 3 * components.count);
    out.append(8);
    appendUInt16(out, height);
    appendUInt16(out, width);
    out.append(UInt8(truncating: components.count));
    for c in components {
        out.append(UInt8(truncating: c.id));
        out.append(UInt8(truncating: (c.h << 4) | c.v));
        out.append(UInt8(truncating: c.quantTable));
    }
}

/// DHT for one table; `kind` 0 is DC, 1 is AC.
func writeHuffmanTable(mutating out: Array[UInt8], kind: Int64, index: Int64, spec: HuffmanSpec) {
    appendMarker(out, 0xC4, 2 + 1 + 16 + spec.values.count);
    out.append(UInt8(truncating: (kind << 4) | index));
    for length in 1..<17 { out.append(UInt8(truncating: spec.bits(length))); }
    for v in spec.values { out.append(UInt8(truncating: v)); }
}

/// SOS. Progressive scans name only the table they use, 0 for the other.
func writeScanHeader(mutating out: Array[UInt8], components: Array[EncoderComponent], scan: Array[Int64], start: Int64, end: Int64, high: Int64, low: Int64, progressive: Bool) {
    appendMarker(out, 0xDA, 6 + 2 * scan.count);
    out.append(UInt8(truncating: scan.count));
    for ci in scan {
        let c = components(ci);
        var dc = c.quantTable;
        var ac = c.quantTable;
        if progressive {
            if start == 0 {
                ac = 0;
                if high != 0 { dc = 0; }
            } else {
                dc = 0;
            }
        }
        out.append(UInt8(truncating: c.id));
        out.append(UInt8(truncating: (dc << 4) | ac));
    }
    out.append(UInt8(truncating: start));
    out.append(UInt8(truncating: end));
    out.append(UInt8(truncating: (high << 4) | low));
}
