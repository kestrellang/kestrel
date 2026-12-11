module images.hdr

import images.(ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, PixelLayout, ChannelOrder, SampleType, ColorInfo, RawImage, deliverImage)

// Radiance HDR: a text header, a resolution line, then one RGBE pixel per
// four bytes (8-bit mantissas sharing an exponent), flat, in old-style runs
// or in per-component run-length encoded scanlines.

/// Radiance HDR (RGBE). Decodes to linear `rgbF32` and encodes `rgbF32`
/// with run-length encoded scanlines.
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(HdrFormat());
/// let sky = try RawImage.load(path: "sky.hdr", formats: formats);   // rgbF32
/// ```
public struct HdrFormat: ImageFormat {
    public init() {}

    public var name: String { "hdr" }
    public var extensions: Array[String] { ["hdr", "pic", "rgbe"] }

    public func matches(header: Array[UInt8]) -> Bool {
        header.count >= 2 and header(0) == 35 and header(1) == 63
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { HdrDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool { layout == rgbF32() }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout { rgbF32() }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        if not image.isInterleaved or not self.canEncode(image.layout) {
            return .Err(ImageError(kind: .layoutMismatch, format: "hdr", message: "HDR writes rgbF32, not \(image.layout.description)"));
        }
        .Ok(encodeHdr(image))
    }
}

func rgbF32() -> PixelLayout { PixelLayout(channels: .rgb, sample: .float32) }

func hdrError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "hdr", message: message) }
func hdrTruncated() -> ImageError { ImageError(kind: .truncated, format: "hdr", message: "pixel data ends early") }

/// Buffers the file and decodes it in `finish`.
struct HdrDecoder: ImageDecoder {
    let options: DecodeOptions;
    var data: Array[UInt8];

    init(options options: DecodeOptions) {
        self.options = options;
        self.data = [];
    }

    mutating func write(input: Array[UInt8], mutating into sink: any ImageSink) -> Result[DecodeStatus, ImageError] {
        self.data.append(contentsOf: input);
        .Ok(.needsInput)
    }

    mutating func finish(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        let image = try decodeHdr(self.data, self.options);
        deliverImage(image, 0, sink);
        .Ok(())
    }
}

/// Where scanline `i`'s pixel `j` lands, from the resolution line.
struct HdrAxes {
    /// True when scanlines run along X (rows), the usual case.
    let rowsAreY: Bool;
    /// The scanline axis counts down the image (-Y) or across from the left (+X).
    let firstForward: Bool;
    /// The position within a scanline counts from the left (+X) or top (-Y).
    let secondForward: Bool;
    let scanlines: Int64;
    let length: Int64;

    var width: Int64 { if self.rowsAreY { self.length } else { self.scanlines } }
    var height: Int64 { if self.rowsAreY { self.scanlines } else { self.length } }

    func offset(scanline i: Int64, position j: Int64) -> Int64 {
        var a = i;
        if not self.firstForward { a = self.scanlines - 1 - i; }
        var b = j;
        if not self.secondForward { b = self.length - 1 - j; }
        if self.rowsAreY { return a * self.width + b; }
        b * self.width + a
    }
}

/// The text up to the next newline, and moves past it.
func readLine(data: Array[UInt8], mutating at: Int64) -> String? {
    if at >= data.count { return .None; }
    var bytes: [UInt8] = [];
    while at < data.count and data(at) != 10 {
        bytes.append(data(at));
        at = at + 1;
    }
    at = at + 1;
    .Some(String(fromUtf8Lossy: bytes))
}

func startsWith(text: String, prefix: String) -> Bool {
    let t = text.bytes;
    let p = prefix.bytes;
    if t.count < p.count { return false; }
    for i in 0..<p.count {
        if t(i) != p(i) { return false; }
    }
    true
}

/// Parses "-Y 512 +X 768" and its seven rotations and flips.
func parseResolution(line: String) -> HdrAxes? {
    var words: [String] = [];
    for word in line.split(by: " ") {
        if word.bytes.count > 0 { words.append(word.toOwned()); }
    }
    if words.count != 4 { return .None; }
    let first = words(0).bytes;
    let second = words(2).bytes;
    if first.count != 2 or second.count != 2 or first(1) == second(1) { return .None; }
    guard let .Some(scanlines) = Int64(parsing: words(1)) else { return .None; }
    guard let .Some(length) = Int64(parsing: words(3)) else { return .None; }
    let rowsAreY = first(1) == 89;
    if not rowsAreY and first(1) != 88 { return .None; }
    // -Y runs top to bottom; +X runs left to right.
    var firstForward = first(0) == 45;
    if not rowsAreY { firstForward = first(0) == 43; }
    var secondForward = second(0) == 43;
    if not rowsAreY { secondForward = second(0) == 45; }
    if scanlines <= 0 or length <= 0 { return .None; }
    .Some(HdrAxes(rowsAreY: rowsAreY, firstForward: firstForward, secondForward: secondForward, scanlines: scanlines, length: length))
}

/// 2^k as a Float32 for k from -149 to 127.
func powerOfTwo(k: Int64) -> Float32 {
    if k >= -126 { return Float32(bitPattern: UInt32(truncating: (k + 127) << 23)); }
    Float32(bitPattern: UInt32(truncating: 1 << (k + 149)))
}

func decodeHdr(data: Array[UInt8], options: DecodeOptions) -> Result[RawImage, ImageError] {
    var at: Int64 = 0;
    guard let .Some(magic) = readLine(data, at) else { return .Err(hdrError("empty file")); }
    if not startsWith(magic, "#?") { return .Err(hdrError("missing #? signature")); }
    // Header variables until a blank line.
    loop {
        guard let .Some(line) = readLine(data, at) else { return .Err(ImageError(kind: .truncated, format: "hdr", message: "header ends early")); }
        if line == "" { break; }
        if startsWith(line, "FORMAT=") and line != "FORMAT=32-bit_rle_rgbe" {
            return .Err(ImageError(kind: .unsupported, format: "hdr", message: "\(line) (only 32-bit_rle_rgbe)"));
        }
    }
    guard let .Some(resolution) = readLine(data, at) else { return .Err(ImageError(kind: .truncated, format: "hdr", message: "missing resolution line")); }
    guard let .Some(axes) = parseResolution(resolution) else { return .Err(hdrError("bad resolution line \(resolution)")); }
    try options.check("hdr", axes.width, axes.height);

    // value = (mantissa + 0.5) * 2^(exponent - 136), Radiance's definition.
    var mantissas: [Float32] = [];
    var scales: [Float32] = [];
    let half: Float32 = 0.5;
    for i in 0..<256 {
        mantissas.append(Float32(rounding: i) + half);
        scales.append(powerOfTwo(i - 136));
    }

    var image = RawImage(width: axes.width, height: axes.height, layout: rgbF32());
    image.color = ColorInfo.linearSrgb;
    var out = image.planes(0).bytes;
    image.planes(0).bytes = [];
    var line = Array[UInt8](repeating: 0, count: axes.length * 4);
    for i in 0..<axes.scanlines {
        at = try readScanline(data, at, line, axes.length);
        for j in 0..<axes.length {
            let e = line(j * 4 + 3);
            let o = axes.offset(scanline: i, position: j) * 12;
            if e == 0 { continue; }
            let scale = scales(Int64(from: e));
            for c in 0..<3 {
                let bits = Int64(from: (mantissas(Int64(from: line(j * 4 + c))) * scale).bitPattern);
                for k in 0..<4 { out(o + c * 4 + k) = UInt8(truncating: bits >> (8 * k)); }
            }
        }
    }
    image.planes(0).bytes = out;
    .Ok(image)
}

/// Reads one scanline of `length` RGBE pixels into `line` and returns
/// where the next starts.
func readScanline(data: Array[UInt8], start: Int64, mutating line: Array[UInt8], length: Int64) -> Result[Int64, ImageError] {
    var at = start;
    if at + 4 > data.count { return .Err(hdrTruncated()); }
    let encoded = length >= 8 and length < 32768 and data(at) == 2 and data(at + 1) == 2 and (data(at + 2) & 128) == 0;
    if encoded and ((Int64(from: data(at + 2)) << 8) | Int64(from: data(at + 3))) == length {
        at = at + 4;
        // Each component run-length encoded in turn: a count over 128 is a
        // run of count - 128, otherwise count literal bytes.
        for c in 0..<4 {
            var j: Int64 = 0;
            while j < length {
                if at >= data.count { return .Err(hdrTruncated()); }
                var count = Int64(from: data(at));
                at = at + 1;
                if count > 128 {
                    count = count - 128;
                    if j + count > length { return .Err(hdrError("run overflows the scanline")); }
                    if at >= data.count { return .Err(hdrTruncated()); }
                    let value = data(at);
                    at = at + 1;
                    for _ in 0..<count {
                        line(j * 4 + c) = value;
                        j = j + 1;
                    }
                } else {
                    if count == 0 or j + count > length { return .Err(hdrError("bad literal count")); }
                    if at + count > data.count { return .Err(hdrTruncated()); }
                    for k in 0..<count { line((j + k) * 4 + c) = data(at + k); }
                    j = j + count;
                    at = at + count;
                }
            }
        }
        return .Ok(at);
    }
    // Flat pixels, where (1, 1, 1, n) repeats the previous pixel n times,
    // shifted 8 bits further for each repeat marker in a row.
    var j: Int64 = 0;
    var shift: Int64 = 0;
    while j < length {
        if at + 4 > data.count { return .Err(hdrTruncated()); }
        if data(at) == 1 and data(at + 1) == 1 and data(at + 2) == 1 {
            if j == 0 { return .Err(hdrError("repeat marker with no pixel before it")); }
            let count = Int64(from: data(at + 3)) << shift;
            if j + count > length { return .Err(hdrError("run overflows the scanline")); }
            for _ in 0..<count {
                for k in 0..<4 { line(j * 4 + k) = line((j - 1) * 4 + k); }
                j = j + 1;
            }
            shift = shift + 8;
        } else {
            for k in 0..<4 { line(j * 4 + k) = data(at + k); }
            j = j + 1;
            shift = 0;
        }
        at = at + 4;
    }
    .Ok(at)
}

func floatAt(bytes: Array[UInt8], at: Int64) -> Float32 {
    var bits: Int64 = 0;
    for k in 0..<4 { bits = bits | (Int64(from: bytes(at + k)) << (8 * k)); }
    Float32(bitPattern: UInt32(truncating: bits))
}

/// One pixel as RGBE: the largest component's binary exponent is shared,
/// each mantissa is the component scaled into 0..255 and rounded down.
/// Negative and NaN components count as 0; values past 2^127 saturate.
func rgbe(r: Float32, g: Float32, b: Float32, mutating out: Array[UInt8], at: Int64) {
    let zero: Float32 = 0.0;
    var c = [r, g, b];
    var largest = zero;
    for i in 0..<3 {
        if not (c(i) > zero) { c(i) = zero; }
        if c(i) > largest { largest = c(i); }
    }
    let field = Int64(from: (largest.bitPattern >> 23) & 255);
    // Zero, subnormal (below 2^-126, under RGBE's smallest step) or out of range.
    if field == 0 {
        for k in 0..<4 { out(at + k) = 0; }
        return;
    }
    if field >= 254 {
        for k in 0..<4 { out(at + k) = 255; }
        return;
    }
    // largest = m * 2^(field - 126) with m in [0.5, 1): exponent byte
    // field + 2, and 256 / 2^(field - 126) scales the components.
    let scale = Float64(bitPattern: UInt64(truncating: (134 - field + 1023) << 52));
    for i in 0..<3 {
        var m = Int64(truncating: Float64(from: c(i)) * scale);
        if m > 255 { m = 255; }
        out(at + i) = UInt8(truncating: m);
    }
    out(at + 3) = UInt8(truncating: field + 2);
}

/// Appends one component's run-length encoding: runs of 4 or more as
/// (128 + n, value), everything between as literal dumps of up to 128.
func appendComponent(mutating out: Array[UInt8], line: Array[UInt8], c: Int64, length: Int64) {
    var j: Int64 = 0;
    while j < length {
        // The next run of at least 4.
        var runStart = j;
        var run: Int64 = 0;
        while runStart < length {
            run = 1;
            while runStart + run < length and run < 127 and line((runStart + run) * 4 + c) == line(runStart * 4 + c) { run = run + 1; }
            if run >= 4 { break; }
            runStart = runStart + run;
        }
        // Literals up to it.
        while j < runStart {
            var n = runStart - j;
            if n > 128 { n = 128; }
            out.append(UInt8(truncating: n));
            for k in 0..<n { out.append(line((j + k) * 4 + c)); }
            j = j + n;
        }
        if runStart < length {
            out.append(UInt8(truncating: 128 + run));
            out.append(line(runStart * 4 + c));
            j = runStart + run;
        }
    }
}

func appendText(mutating out: Array[UInt8], text: String) {
    for b in text.bytes { out.append(b); }
}

func encodeHdr(image: RawImage) -> Array[UInt8] {
    let plane = image.planes(0);
    let width = image.width;
    let height = image.height;
    var out: [UInt8] = [];
    appendText(out, "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y \(height) +X \(width)\n");
    var line = Array[UInt8](repeating: 0, count: width * 4);
    let encoded = width >= 8 and width < 32768;
    for y in 0..<height {
        let start = y * plane.strideBytes;
        for x in 0..<width {
            let p = start + x * 12;
            rgbe(floatAt(plane.bytes, p), floatAt(plane.bytes, p + 4), floatAt(plane.bytes, p + 8), line, x * 4);
        }
        if not encoded {
            out.append(contentsOf: line);
            continue;
        }
        out.append(2);
        out.append(2);
        out.append(UInt8(truncating: width >> 8));
        out.append(UInt8(truncating: width));
        for c in 0..<4 { appendComponent(out, line, c, width); }
    }
    out
}
