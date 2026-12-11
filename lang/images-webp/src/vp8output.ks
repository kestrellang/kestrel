module images.webp

// Turns a decoded VP8 frame into RGB(A) pixels with libwebp's "fancy"
// chroma upsampling (dsp/upsampling.c, dec/io_dec.c) and YUV conversion
// (dsp/yuv.h), and decodes ALPH chunks (dec/alpha_dec.c, dsp/filters.c).

/// MultHi: 8.8 fixed point multiply.
func multiplyHigh(v: Int64, coefficient: Int64) -> Int64 { (v * coefficient) >> 8 }

/// VP8Clip8: from 14-bit fixed point to a byte.
func clip8(v: Int64) -> UInt8 {
    if (v & !16383) == 0 { return UInt8(truncating: v >> 6); }
    if v < 0 { return 0; }
    255
}

/// Upsamples one row of chroma: `near` is the chroma row closest to the
/// output row and `far` the other neighbor; both start at `nearAt` and
/// `farAt` in `plane`. Writes `width` samples to `out`.
func upsampleRow(plane: Array[UInt8], nearAt: Int64, farAt: Int64, width: Int64, mutating out: Array[UInt8]) {
    let n0 = Int64(from: plane(nearAt));
    let f0 = Int64(from: plane(farAt));
    out(0) = UInt8(truncating: (3 * n0 + f0 + 2) >> 2);
    var nearLeft = n0;
    var farLeft = f0;
    let pairs = (width - 1) >> 1;
    for x in 1..<(pairs + 1) {
        let n = Int64(from: plane(nearAt + x));
        let f = Int64(from: plane(farAt + x));
        let average = nearLeft + n + farLeft + f + 8;
        let diagonal12 = (average + 2 * (n + farLeft)) >> 3;
        let diagonal03 = (average + 2 * (nearLeft + f)) >> 3;
        out(2 * x - 1) = UInt8(truncating: (diagonal12 + nearLeft) >> 1);
        out(2 * x) = UInt8(truncating: (diagonal03 + n) >> 1);
        nearLeft = n;
        farLeft = f;
    }
    if (width & 1) == 0 {
        out(width - 1) = UInt8(truncating: (3 * nearLeft + farLeft + 2) >> 2);
    }
}

/// Converts a frame to interleaved RGB, or RGBA when `alpha` is given.
func frameToRgb(frame: YuvFrame, alpha: Array[UInt8]?) -> Array[UInt8] {
    let width = frame.width;
    let height = frame.height;
    var channels: Int64 = 3;
    if let .Some(_) = alpha { channels = 4; }
    var out = Array[UInt8](repeating: 255, count: width * height * channels);
    var u = Array[UInt8](repeating: 0, count: width);
    var v = Array[UInt8](repeating: 0, count: width);
    let uvs = frame.uvStride;
    let lastUv = (height - 1) >> 1;
    for y in 0..<height {
        // Row 0 and the last row of an even height use one chroma row;
        // others blend the two chroma rows around them.
        var near = y >> 1;
        var far = near;
        if y > 0 {
            if (y & 1) == 1 {
                far = near + 1;
                if far > lastUv { far = near; }
            } else {
                far = near - 1;
            }
        }
        upsampleRow(frame.u, near * uvs, far * uvs, width, u);
        upsampleRow(frame.v, near * uvs, far * uvs, width, v);
        let row = y * frame.yStride;
        var at = y * width * channels;
        for x in 0..<width {
            let luma = multiplyHigh(Int64(from: frame.y(row + x)), 19077);
            let cb = Int64(from: u(x));
            let cr = Int64(from: v(x));
            out(at) = clip8(luma + multiplyHigh(cr, 26149) - 14234);
            out(at + 1) = clip8(luma - multiplyHigh(cb, 6419) - multiplyHigh(cr, 13320) + 8708);
            out(at + 2) = clip8(luma + multiplyHigh(cb, 33050) - 17685);
            at = at + channels;
        }
    }
    if let .Some(a) = alpha {
        for i in 0..<(width * height) { out(i * 4 + 3) = a(i); }
    }
    out
}

/// Decodes an ALPH chunk's payload to one alpha byte per pixel.
func decodeAlpha(data: Array[UInt8], start: Int64, size: Int64, width: Int64, height: Int64) -> Result[Array[UInt8], String] {
    if size <= 1 { return .Err("short ALPH chunk"); }
    let header = Int64(from: data(start));
    let method = header & 3;
    let filter = (header >> 2) & 3;
    // Bits 4-5 flag preprocessing, which only matters to dithering.
    if method > 1 or (header >> 6) != 0 { return .Err("bad ALPH header"); }
    var alpha = Array[UInt8](repeating: 0, count: width * height);
    if method == 0 {
        if size - 1 < width * height { return .Err("short ALPH data"); }
        for i in 0..<(width * height) { alpha(i) = data(start + 1 + i); }
    } else {
        // A VP8L image stream without its header; alpha is the green channel.
        let pixels = match decodeLossless(data, start + 1, start + size, width, height) {
            .Ok(p) => p,
            .Err(message) => { return .Err(message); }
        };
        for i in 0..<(width * height) { alpha(i) = UInt8(truncating: pixels(i) >> 8); }
    }
    unfilterAlpha(alpha, filter, width, height);
    .Ok(alpha)
}

/// Undoes the ALPH prediction filter in place. The first row always
/// predicts horizontally, starting from 0.
func unfilterAlpha(mutating alpha: Array[UInt8], filter: Int64, width: Int64, height: Int64) {
    if filter == 0 { return; }
    for y in 0..<height {
        let row = y * width;
        if y == 0 or filter == 1 {
            var prediction: Int64 = 0;
            if y > 0 { prediction = Int64(from: alpha(row - width)); }
            for x in 0..<width {
                let value = (prediction + Int64(from: alpha(row + x))) & 255;
                alpha(row + x) = UInt8(truncating: value);
                prediction = value;
            }
        } else if filter == 2 {
            for x in 0..<width {
                alpha(row + x) = UInt8(truncating: (Int64(from: alpha(row - width + x)) + Int64(from: alpha(row + x))) & 255);
            }
        } else {
            var left = Int64(from: alpha(row - width));
            var topLeft = left;
            for x in 0..<width {
                let top = Int64(from: alpha(row - width + x));
                var prediction = left + top - topLeft;
                if prediction < 0 { prediction = 0; }
                if prediction > 255 { prediction = 255; }
                left = (Int64(from: alpha(row + x)) + prediction) & 255;
                topLeft = top;
                alpha(row + x) = UInt8(truncating: left);
            }
        }
    }
}
