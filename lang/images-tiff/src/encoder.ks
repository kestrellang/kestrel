module images.tiff

import deflate.(Zlib)
import images.(RawImage, EncodeOptions, PixelLayout, ChannelOrder, AlphaMode)

// The TIFF writer: one little-endian page in strips of about 64 KiB,
// uncompressed or Deflate with horizontal differencing (integers) or the
// floating-point predictor (floats).

/// TIFF's photometric interpretation for a layout we write, or -1.
func tiffPhotometric(layout: PixelLayout) -> Int64 {
    let c = layout.channels;
    let s = layout.sample;
    let integer = s == .uint8 or s == .uint16;
    if s == .float32 and (c == .gray or c == .grayAlpha) { return 1; }
    if s == .float32 and (c == .rgb or c == .rgba) { return 2; }
    if not integer { return -1; }
    if c == .gray or c == .grayAlpha { return 1; }
    if c == .rgb or c == .rgba { return 2; }
    if c == .cmyk and s == .uint8 { return 5; }
    return -1;
}

/// An IFD entry to write: tag, type and values.
struct OutEntry {
    let tag: Int64;
    let kind: Int64;
    let values: Array[Int64];
    /// Raw bytes for BYTE/UNDEFINED/ASCII fields, used instead of `values`.
    let bytes: Array[UInt8];
}

func putLE(mutating out: Array[UInt8], value: Int64, size: Int64) {
    for k in 0..<size { out.append(UInt8(truncating: value >> (8 * k))); }
}

func encodeTiff(image: RawImage, compression: TiffCompression, options: EncodeOptions) -> Array[UInt8] {
    let plane = image.planes(0);
    let layout = plane.layout;
    let samples = layout.channels.count;
    let sampleBytes = layout.sample.bytes;
    let rowBytes = image.width * samples * sampleBytes;
    var rowsPerStrip = 65536 / rowBytes;
    if rowsPerStrip < 1 { rowsPerStrip = 1; }
    if rowsPerStrip > image.height { rowsPerStrip = image.height; }
    let deflated = match compression {
        .none => false,
        .deflate => true
    };
    var predictor: Int64 = 1;
    if deflated {
        predictor = 2;
        if layout.sample.isFloat { predictor = 3; }
    }
    // Strips, compressed, after the 8-byte header.
    var data: [UInt8] = [];
    var offsets: [Int64] = [];
    var counts: [Int64] = [];
    var y: Int64 = 0;
    while y < image.height {
        var rows = rowsPerStrip;
        if y + rows > image.height { rows = image.height - y; }
        var strip: [UInt8] = [];
        strip.reserveCapacity(rows * rowBytes);
        for r in 0..<rows {
            let start = (y + r) * plane.strideBytes;
            for i in 0..<rowBytes { strip.append(plane.bytes(start + i)); }
        }
        if predictor == 2 { applyHorizontalPredictor(strip, image.width, rows, samples, sampleBytes); }
        if predictor == 3 { applyFloatPredictor(strip, image.width, rows, samples, sampleBytes); }
        if deflated { strip = Zlib.compress(strip); }
        offsets.append(8 + data.count);
        counts.append(strip.count);
        data.append(contentsOf: strip);
        if (data.count & 1) == 1 { data.append(0); }
        y = y + rows;
    }
    var entries: [OutEntry] = [];
    let none: [UInt8] = [];
    entries.append(OutEntry(tag: 256, kind: 4, values: [image.width], bytes: none));
    entries.append(OutEntry(tag: 257, kind: 4, values: [image.height], bytes: none));
    var bits: [Int64] = [];
    for _ in 0..<samples { bits.append(sampleBytes * 8); }
    entries.append(OutEntry(tag: 258, kind: 3, values: bits, bytes: none));
    var compressionValue: Int64 = 1;
    if deflated { compressionValue = 8; }
    entries.append(OutEntry(tag: 259, kind: 3, values: [compressionValue], bytes: none));
    entries.append(OutEntry(tag: 262, kind: 3, values: [tiffPhotometric(layout)], bytes: none));
    entries.append(OutEntry(tag: 273, kind: 4, values: offsets, bytes: none));
    entries.append(OutEntry(tag: 277, kind: 3, values: [samples], bytes: none));
    entries.append(OutEntry(tag: 278, kind: 4, values: [rowsPerStrip], bytes: none));
    entries.append(OutEntry(tag: 279, kind: 4, values: counts, bytes: none));
    let metadata = image.metadata;
    if let .Some(dpm) = metadata.dotsPerMeter {
        // Pixels per centimeter, as rationals over 100.
        entries.append(OutEntry(tag: 282, kind: 5, values: [dpm.0, 10000], bytes: none));
        entries.append(OutEntry(tag: 283, kind: 5, values: [dpm.1, 10000], bytes: none));
    }
    entries.append(OutEntry(tag: 284, kind: 3, values: [1], bytes: none));
    if let .Some(_) = metadata.dotsPerMeter { entries.append(OutEntry(tag: 296, kind: 3, values: [3], bytes: none)); }
    if predictor != 1 { entries.append(OutEntry(tag: 317, kind: 3, values: [predictor], bytes: none)); }
    if layout.channels.hasAlpha {
        var extra: Int64 = 2;
        if image.alpha == .premultiplied { extra = 1; }
        entries.append(OutEntry(tag: 338, kind: 3, values: [extra], bytes: none));
    }
    if layout.sample.isFloat {
        var formats: [Int64] = [];
        for _ in 0..<samples { formats.append(3); }
        entries.append(OutEntry(tag: 339, kind: 3, values: formats, bytes: none));
    }
    if options.keepMetadata {
        if let .Some(xmp) = metadata.xmp {
            var bytes: [UInt8] = [];
            for b in xmp.bytes { bytes.append(b); }
            entries.append(OutEntry(tag: 700, kind: 1, values: [], bytes: bytes));
        }
        if let .Some(icc) = metadata.iccProfile { entries.append(OutEntry(tag: 34675, kind: 7, values: [], bytes: icc)); }
    }
    // Header, strips, then the directory and the values too big for it.
    var out: [UInt8] = [0x49, 0x49, 42, 0];
    let directoryAt = 8 + data.count;
    putLE(out, directoryAt, 4);
    out.append(contentsOf: data);
    var extra: [UInt8] = [];
    let extraAt = directoryAt + 2 + entries.count * 12 + 4;
    putLE(out, entries.count, 2);
    for entry in entries {
        putLE(out, entry.tag, 2);
        putLE(out, entry.kind, 2);
        var payload: [UInt8] = [];
        if entry.kind == 1 or entry.kind == 7 {
            payload = entry.bytes;
            putLE(out, payload.count, 4);
        } else {
            let size = typeSize(entry.kind);
            var count = entry.values.count;
            if entry.kind == 5 {
                count = count / 2;
                for v in entry.values { putLE(payload, v, 4); }
            } else {
                for v in entry.values { putLE(payload, v, size); }
            }
            putLE(out, count, 4);
        }
        if payload.count <= 4 {
            out.append(contentsOf: payload);
            for _ in payload.count..<4 { out.append(0); }
        } else {
            putLE(out, extraAt + extra.count, 4);
            extra.append(contentsOf: payload);
            if (extra.count & 1) == 1 { extra.append(0); }
        }
    }
    putLE(out, 0, 4);
    out.append(contentsOf: extra);
    out
}

func applyHorizontalPredictor(mutating data: Array[UInt8], width: Int64, rows: Int64, samples: Int64, bytesPerSample: Int64) {
    let rowBytes = width * samples * bytesPerSample;
    for y in 0..<rows {
        let start = y * rowBytes;
        // Right to left, so each difference uses the original neighbor.
        var i = width * samples - 1;
        while i >= samples {
            let at = start + i * bytesPerSample;
            let before = at - samples * bytesPerSample;
            let value = readSample(data, at, bytesPerSample, false) - readSample(data, before, bytesPerSample, false);
            writeSample(data, at, bytesPerSample, false, value);
            i = i - 1;
        }
    }
}

func applyFloatPredictor(mutating data: Array[UInt8], width: Int64, rows: Int64, samples: Int64, bytesPerSample: Int64) {
    let count = width * samples;
    let rowBytes = count * bytesPerSample;
    var row = Array[UInt8](repeating: 0, count: rowBytes);
    for y in 0..<rows {
        let start = y * rowBytes;
        // Group byte k of every sample, most significant first.
        for i in 0..<count {
            for k in 0..<bytesPerSample { row(k * count + i) = data(start + i * bytesPerSample + bytesPerSample - 1 - k); }
        }
        var i = rowBytes - 1;
        while i >= samples {
            row(i) = UInt8(truncating: Int64(from: row(i)) - Int64(from: row(i - samples)));
            i = i - 1;
        }
        for j in 0..<rowBytes { data(start + j) = row(j); }
    }
}
