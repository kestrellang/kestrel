module images.jpeg

// Entropy decoding of one scan, sequential or progressive (JPEG Annex F
// and G), into sample planes or coefficient buffers.

/// One frame component (SOF) and the geometry derived from it.
struct Component {
    let id: Int64;
    let h: Int64;
    let v: Int64;
    let quantSlot: Int64;
    /// Samples after downsampling: ceil(image size × factor / max factor).
    let downsampledWidth: Int64;
    let downsampledHeight: Int64;
    /// Blocks that hold image samples.
    let widthInBlocks: Int64;
    let heightInBlocks: Int64;
    /// Blocks including interleaved MCU padding: the plane's size.
    let blocksPerLine: Int64;
    let blocksPerColumn: Int64;

    /// Bytes per sample-plane row.
    var stride: Int64 { self.blocksPerLine * 8 }
}

/// What one SOS asks for.
struct ScanParameters {
    /// Indices into the frame's components, in scan order.
    let components: Array[Int64];
    let dcSlots: Array[Int64];
    let acSlots: Array[Int64];
    /// Spectral selection and successive approximation.
    let start: Int64;
    let end: Int64;
    let high: Int64;
    let low: Int64;
}

/// Decodes the entropy-coded data in `data[position..<end]`. Sequential
/// scans write samples straight into `planes`; progressive scans add to
/// `coefficients`. Returns an error message, or "" on success.
func decodeScan(data: Array[UInt8], position: Int64, end: Int64, scan: ScanParameters, frame: Array[Component], progressive: Bool, restartInterval: Int64, dcTables: Array[HuffmanTable], acTables: Array[HuffmanTable], quant: Array[Array[Int64]], mutating planes: Array[Array[UInt8]], mutating coefficients: Array[Array[Int16]]) -> String {
    var reader = BitReader(data: data, position: position, end: end);
    let count = scan.components.count;
    // Writable pointers into each scan component's buffer.
    var samplePointers: Array[Pointer[UInt8]] = [];
    var coefficientPointers: Array[Pointer[Int16]] = [];
    for ci in scan.components {
        if progressive {
            coefficients(ci).ensureUnique();
            coefficientPointers.append(coefficients(ci).asUnsafeSlice().pointer);
        } else {
            planes(ci).ensureUnique();
            samplePointers.append(planes(ci).asUnsafeSlice().pointer);
        }
    }
    var block = Array[Int16](repeating: 0, count: 64);
    var work = Array[Int64](repeating: 0, count: 72);
    var predictions = Array[Int64](repeating: 0, count: 4);
    var eobRun: Int64 = 0;
    var mcusX: Int64 = 0;
    var mcusY: Int64 = 0;
    if count == 1 {
        // A non-interleaved scan covers only the blocks with image data.
        let c = frame(scan.components(0));
        mcusX = c.widthInBlocks;
        mcusY = c.heightInBlocks;
    } else {
        let first = frame(scan.components(0));
        mcusX = first.blocksPerLine / first.h;
        mcusY = first.blocksPerColumn / first.v;
    }
    var restartsLeft = restartInterval;
    for my in 0..<mcusY {
        for mx in 0..<mcusX {
            if restartInterval > 0 {
                if restartsLeft == 0 {
                    if not reader.restart() { return "missing restart marker"; }
                    for i in 0..<4 { predictions(i) = 0; }
                    eobRun = 0;
                    restartsLeft = restartInterval;
                }
                restartsLeft = restartsLeft - 1;
            }
            for si in 0..<count {
                let c = frame(scan.components(si));
                var across: Int64 = 1;
                var down: Int64 = 1;
                if count > 1 {
                    across = c.h;
                    down = c.v;
                }
                for by in 0..<down {
                    for bx in 0..<across {
                        let col = mx * across + bx;
                        let row = my * down + by;
                        if not progressive {
                            let ok = decodeSequentialBlock(reader, dcTables(scan.dcSlots(si)), acTables(scan.acSlots(si)), predictions, si, block);
                            if not ok { return "bad Huffman code"; }
                            inverseDct(block.asUnsafeSlice().pointer, quant(scan.components(si)), work, samplePointers(si), row * 8 * c.stride + col * 8, c.stride);
                            continue;
                        }
                        let target = coefficientPointers(si).offset(by: (row * c.blocksPerLine + col) * 64);
                        var ok = true;
                        if scan.start == 0 {
                            ok = decodeDcProgressive(reader, dcTables(scan.dcSlots(si)), predictions, si, scan.high, scan.low, target);
                        } else if scan.high == 0 {
                            ok = decodeAcFirst(reader, acTables(scan.acSlots(si)), eobRun, scan.start, scan.end, scan.low, target);
                        } else {
                            ok = decodeAcRefine(reader, acTables(scan.acSlots(si)), eobRun, scan.start, scan.end, scan.low, target);
                        }
                        if not ok { return "bad Huffman code"; }
                    }
                }
            }
        }
    }
    ""
}

/// One baseline block into `block` (natural order): DC difference, then
/// run/size-coded AC coefficients.
func decodeSequentialBlock(mutating reader: BitReader, dc: HuffmanTable, ac: HuffmanTable, mutating predictions: Array[Int64], slot: Int64, mutating block: Array[Int16]) -> Bool {
    block.ensureUnique();
    let p = block.asUnsafeSlice().pointer;
    for i in 0..<64 { unsafe p.offset(by: i).write(0); }
    let t = reader.decode(dc);
    if t < 0 or t > 16 { return false; }
    let prediction = predictions(slot) + reader.signed(t);
    predictions(slot) = prediction;
    unsafe p.write(Int16(truncating: prediction));
    var k: Int64 = 1;
    while k < 64 {
        let rs = reader.decode(ac);
        if rs < 0 { return false; }
        let r = rs >> 4;
        let s = rs & 15;
        if s != 0 {
            k = k + r;
            if k > 63 { k = 63; }
            unsafe p.offset(by: zigzag(k)).write(Int16(truncating: reader.signed(s)));
        } else {
            if r != 15 { break; }
            k = k + 15;
        }
        k = k + 1;
    }
    true
}

/// A progressive DC scan: the first pass sets the coefficient's high
/// bits, refinements add one bit each.
func decodeDcProgressive(mutating reader: BitReader, dc: HuffmanTable, mutating predictions: Array[Int64], slot: Int64, high: Int64, low: Int64, target: Pointer[Int16]) -> Bool {
    if high == 0 {
        let t = reader.decode(dc);
        if t < 0 or t > 16 { return false; }
        let prediction = predictions(slot) + reader.signed(t);
        predictions(slot) = prediction;
        unsafe target.write(Int16(truncating: prediction << low));
        return true;
    }
    if reader.bit() != 0 {
        unsafe target.write(target.read() | Int16(truncating: 1 << low));
    }
    true
}

/// A progressive AC scan's first pass over coefficients start...end.
func decodeAcFirst(mutating reader: BitReader, ac: HuffmanTable, mutating eobRun: Int64, start: Int64, end: Int64, low: Int64, target: Pointer[Int16]) -> Bool {
    if eobRun > 0 {
        eobRun = eobRun - 1;
        return true;
    }
    var k = start;
    while k <= end {
        let rs = reader.decode(ac);
        if rs < 0 { return false; }
        let r = rs >> 4;
        let s = rs & 15;
        if s != 0 {
            k = k + r;
            if k > 63 { k = 63; }
            unsafe target.offset(by: zigzag(k)).write(Int16(truncating: reader.signed(s) << low));
        } else {
            if r != 15 {
                eobRun = (1 << r) + reader.bits(r) - 1;
                break;
            }
            k = k + 15;
        }
        k = k + 1;
    }
    true
}

/// Adds one correction bit to a coefficient that is already nonzero.
func refineCoefficient(mutating reader: BitReader, at: Pointer[Int16], bit: Int64) {
    let value = unsafe Int64(from: at.read());
    if reader.bit() == 0 or (value & bit) != 0 { return; }
    if value >= 0 {
        unsafe at.write(Int16(truncating: value + bit));
    } else {
        unsafe at.write(Int16(truncating: value - bit));
    }
}

/// A progressive AC refinement pass (libjpeg's decode_mcu_AC_refine):
/// new coefficients of magnitude 1 << low, and a correction bit for each
/// nonzero coefficient passed over.
func decodeAcRefine(mutating reader: BitReader, ac: HuffmanTable, mutating eobRun: Int64, start: Int64, end: Int64, low: Int64, target: Pointer[Int16]) -> Bool {
    let bit: Int64 = 1 << low;
    var k = start;
    if eobRun == 0 {
        while k <= end {
            let rs = reader.decode(ac);
            if rs < 0 { return false; }
            var r = rs >> 4;
            let s = rs & 15;
            var value: Int64 = 0;
            if s != 0 {
                if s != 1 { return false; }
                value = 0 - bit;
                if reader.bit() != 0 { value = bit; }
            } else if r != 15 {
                eobRun = (1 << r) + reader.bits(r);
                break;
            }
            // Skip r zero coefficients, refining the nonzero ones passed.
            while k <= end {
                let at = target.offset(by: zigzag(k));
                if unsafe at.read() != 0 {
                    refineCoefficient(reader, at, bit);
                } else {
                    if r == 0 { break; }
                    r = r - 1;
                }
                k = k + 1;
            }
            if value != 0 and k <= end {
                unsafe target.offset(by: zigzag(k)).write(Int16(truncating: value));
            }
            k = k + 1;
        }
    }
    if eobRun > 0 {
        while k <= end {
            let at = target.offset(by: zigzag(k));
            if unsafe at.read() != 0 { refineCoefficient(reader, at, bit); }
            k = k + 1;
        }
        eobRun = eobRun - 1;
    }
    true
}
