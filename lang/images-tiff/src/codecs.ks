module images.tiff

import deflate.(Zlib)

// TIFF's compression schemes and predictors: LZW (current and pre-6.0
// bit order), PackBits, Deflate, horizontal differencing and the
// floating-point predictor.

/// Expands one strip or tile. `expected` is the uncompressed size; output
/// is cut or zero-padded to it, as libtiff does with short data.
func decompressChunk(data: Array[UInt8], compression: Int64, expected: Int64) -> Result[Array[UInt8], String] {
    var out: Array[UInt8] = [];
    if compression == 1 {
        out = data;
    } else if compression == 5 {
        out = try decompressTiffLzw(data, expected);
    } else if compression == 8 or compression == 32946 {
        out = match Zlib.decompress(data.asSlice()) {
            .Ok(bytes) => bytes,
            .Err(_) => { return .Err("bad Deflate data"); }
        };
    } else if compression == 32773 {
        out = unpackBits(data, expected);
    } else {
        return .Err("compression \(compression) is not supported");
    }
    if out.count > expected { out.removeSubrange(expected..<out.count); }
    while out.count < expected { out.append(0); }
    .Ok(out)
}

/// TIFF LZW: codes most significant bit first, widening one code early.
/// Files from before TIFF 6.0 pack codes least significant bit first and
/// widen on time; they start with a clear code read the other way.
func decompressTiffLzw(data: Array[UInt8], expected: Int64) -> Result[Array[UInt8], String] {
    let oldStyle = data.count >= 2 and data(0) == 0 and (data(1) & 1) == 1;
    var prefix = Array[Int64](repeating: 0, count: 4096);
    var suffix = Array[UInt8](repeating: 0, count: 4096);
    var lengths = Array[Int64](repeating: 0, count: 4096);
    var firsts = Array[UInt8](repeating: 0, count: 4096);
    for i in 0..<256 {
        suffix(i) = UInt8(truncating: i);
        firsts(i) = UInt8(truncating: i);
        lengths(i) = 1;
    }
    var out: [UInt8] = [];
    out.reserveCapacity(expected);
    var stack = Array[UInt8](repeating: 0, count: 4096);
    var size: Int64 = 9;
    var next: Int64 = 258;
    var previous: Int64 = -1;
    var buffer: Int64 = 0;
    var bits: Int64 = 0;
    var at: Int64 = 0;
    // The current scheme widens when the next code would need the wider
    // width minus one.
    var early: Int64 = 1;
    if oldStyle { early = 0; }
    loop {
        while bits < size {
            if at >= data.count { return .Ok(out); }
            if oldStyle {
                buffer = buffer | (Int64(from: data(at)) << bits);
            } else {
                buffer = (buffer << 8) | Int64(from: data(at));
            }
            at = at + 1;
            bits = bits + 8;
        }
        var code: Int64 = 0;
        if oldStyle {
            code = buffer & ((1 << size) - 1);
            buffer = buffer >> size;
        } else {
            code = (buffer >> (bits - size)) & ((1 << size) - 1);
            buffer = buffer & ((1 << (bits - size)) - 1);
        }
        bits = bits - size;
        if code == 257 { return .Ok(out); }
        if code == 256 {
            size = 9;
            next = 258;
            previous = -1;
            continue;
        }
        if previous < 0 {
            if code > 255 { return .Err("LZW code before any data"); }
            out.append(UInt8(truncating: code));
            previous = code;
            continue;
        }
        if code > next { return .Err("bad LZW code"); }
        var first = firsts(previous);
        if code < next { first = firsts(code); }
        if next < 4096 {
            prefix(next) = previous;
            suffix(next) = first;
            firsts(next) = firsts(previous);
            lengths(next) = lengths(previous) + 1;
            next = next + 1;
        }
        if next + early >= (1 << size) and size < 12 { size = size + 1; }
        let length = lengths(code);
        var c = code;
        var i = length - 1;
        while i >= 0 {
            stack(i) = suffix(c);
            c = prefix(c);
            i = i - 1;
        }
        for j in 0..<length { out.append(stack(j)); }
        previous = code;
        if out.count >= expected { return .Ok(out); }
    }
}

/// PackBits: a count byte n, then n + 1 literal bytes (n < 128) or one
/// byte repeated 257 - n times (n > 128); 128 is a no-op.
func unpackBits(data: Array[UInt8], expected: Int64) -> Array[UInt8] {
    var out: [UInt8] = [];
    out.reserveCapacity(expected);
    var at: Int64 = 0;
    while at < data.count and out.count < expected {
        let n = Int64(from: data(at));
        at = at + 1;
        if n < 128 {
            for k in 0..<(n + 1) {
                if at + k < data.count { out.append(data(at + k)); }
            }
            at = at + n + 1;
        } else if n > 128 {
            if at >= data.count { break; }
            for _ in 0..<(257 - n) { out.append(data(at)); }
            at = at + 1;
        }
    }
    out
}

/// Undoes horizontal differencing in place: each sample is stored as the
/// difference from the same sample of the pixel to its left.
func undoHorizontalPredictor(mutating data: Array[UInt8], width: Int64, rows: Int64, samples: Int64, bytesPerSample: Int64, bigEndian: Bool) {
    let rowBytes = width * samples * bytesPerSample;
    for y in 0..<rows {
        let start = y * rowBytes;
        if bytesPerSample == 1 {
            for i in samples..<(width * samples) {
                data(start + i) = UInt8(truncating: Int64(from: data(start + i)) + Int64(from: data(start + i - samples)));
            }
            continue;
        }
        let stride = samples * bytesPerSample;
        for i in samples..<(width * samples) {
            let at = start + i * bytesPerSample;
            let value = readSample(data, at, bytesPerSample, bigEndian) + readSample(data, at - stride, bytesPerSample, bigEndian);
            writeSample(data, at, bytesPerSample, bigEndian, value);
        }
    }
}

/// Undoes the floating-point predictor (TIFF Technical Note 3): bytes are
/// differenced across the row, then stored grouped by significance.
func undoFloatPredictor(mutating data: Array[UInt8], width: Int64, rows: Int64, samples: Int64, bytesPerSample: Int64, bigEndian: Bool) {
    let count = width * samples;
    let rowBytes = count * bytesPerSample;
    var row = Array[UInt8](repeating: 0, count: rowBytes);
    for y in 0..<rows {
        let start = y * rowBytes;
        for i in samples..<rowBytes {
            data(start + i) = UInt8(truncating: Int64(from: data(start + i)) + Int64(from: data(start + i - samples)));
        }
        // Byte k of every sample is stored together, most significant first.
        for i in 0..<count {
            for k in 0..<bytesPerSample {
                let stored = data(start + k * count + i);
                var target = k;
                if not bigEndian { target = bytesPerSample - 1 - k; }
                row(i * bytesPerSample + target) = stored;
            }
        }
        for i in 0..<rowBytes { data(start + i) = row(i); }
    }
}

func readSample(data: Array[UInt8], at: Int64, bytes: Int64, bigEndian: Bool) -> Int64 {
    var value: Int64 = 0;
    for k in 0..<bytes {
        let b = Int64(from: data(at + k));
        if bigEndian { value = (value << 8) | b; } else { value = value | (b << (8 * k)); }
    }
    value
}

func writeSample(mutating data: Array[UInt8], at: Int64, bytes: Int64, bigEndian: Bool, value: Int64) {
    for k in 0..<bytes {
        var shift = 8 * k;
        if bigEndian { shift = 8 * (bytes - 1 - k); }
        data(at + k) = UInt8(truncating: value >> shift);
    }
}
