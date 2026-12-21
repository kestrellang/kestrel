module images.pnm

import images.(ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, PixelLayout, ChannelOrder, SampleType, AlphaMode, RawImage, deliverImage)

// Netpbm: PBM (P1, P4), PGM (P2, P5), PPM (P3, P6) and PAM (P7), plain
// (ASCII) and raw, 1 to 16 bits, and PFM (PF, Pf) floats. A file may hold
// several images back to back.

/// The Netpbm family plus PFM. Encodes PGM and PPM for gray and RGB, PAM
/// for alpha, and PFM for floats.
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(PnmFormat());
/// let image = try Image[Rgb8].load(path: "frame.ppm", formats: formats);
/// ```
public struct PnmFormat: ImageFormat {
    public init() {}

    public var name: String { "pnm" }
    public var extensions: Array[String] { ["pnm", "pbm", "pgm", "ppm", "pam", "pfm"] }

    public func matches(header: Array[UInt8]) -> Bool {
        if header.count < 3 or header(0) != 80 { return false; }
        let kind = header(1);
        let digit = kind >= 49 and kind <= 55;
        let float = kind == 70 or kind == 102;
        (digit or float) and isSpace(header(2))
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { PnmDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool {
        let c = layout.channels;
        let known = c == .gray or c == .grayAlpha or c == .rgb or c == .rgba;
        if layout.sample == .float32 { return c == .gray or c == .rgb; }
        known and (layout.sample == .uint8 or layout.sample == .uint16)
    }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout {
        if layout.sample.isFloat {
            if layout.channels == .gray or layout.channels == .grayAlpha { return PixelLayout(channels: .gray, sample: .float32); }
            return PixelLayout(channels: .rgb, sample: .float32);
        }
        var channels = ChannelOrder.rgb;
        if layout.channels == .gray { channels = .gray; }
        if layout.channels == .grayAlpha { channels = .grayAlpha; }
        if layout.channels.hasAlpha and channels == .rgb { channels = .rgba; }
        var sample = SampleType.uint8;
        if layout.sample.bytes >= 2 { sample = .uint16; }
        PixelLayout(channels: channels, sample: sample)
    }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        if not image.isInterleaved or not self.canEncode(image.layout) {
            return .Err(ImageError(kind: .layoutMismatch, format: "pnm", message: "PNM can't write \(image.layout.description) directly"));
        }
        .Ok(encodePnm(image))
    }
}

func pnmError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "pnm", message: message) }

func isSpace(b: UInt8) -> Bool { b == 32 or b == 9 or b == 10 or b == 13 or b == 11 or b == 12 }

struct PnmDecoder: ImageDecoder {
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

    /// Decodes every image in the file; trailing whitespace is allowed.
    mutating func finish(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        var reader = PnmReader(data: self.data, at: 0);
        var index: Int64 = 0;
        loop {
            reader.skipSpace();
            if reader.at >= self.data.count {
                if index == 0 { return .Err(ImageError(kind: .truncated, format: "pnm", message: "empty file")); }
                return .Ok(());
            }
            let image = try reader.image(self.options);
            deliverImage(image, index, sink);
            index = index + 1;
        }
    }
}

/// A cursor over the file.
struct PnmReader {
    let data: Array[UInt8];
    var at: Int64;

    mutating func skipSpace() {
        while self.at < self.data.count and isSpace(self.data(self.at)) { self.at = self.at + 1; }
    }

    /// Skips whitespace and `#` comments (which run to the end of the line).
    mutating func skipSpaceAndComments() {
        loop {
            self.skipSpace();
            if self.at >= self.data.count or self.data(self.at) != 35 { return; }
            while self.at < self.data.count and self.data(self.at) != 10 and self.data(self.at) != 13 { self.at = self.at + 1; }
        }
    }

    /// Skips past the next line break.
    mutating func skipLine() {
        while self.at < self.data.count and self.data(self.at) != 10 { self.at = self.at + 1; }
        self.at = self.at + 1;
    }

    /// The next whitespace-separated word.
    mutating func word() -> String {
        self.skipSpaceAndComments();
        var bytes: [UInt8] = [];
        while self.at < self.data.count and not isSpace(self.data(self.at)) and self.data(self.at) != 35 {
            bytes.append(self.data(self.at));
            self.at = self.at + 1;
        }
        String(fromUtf8Lossy: bytes)
    }

    /// The next unsigned decimal number, or -1.
    mutating func number() -> Int64 {
        self.skipSpaceAndComments();
        var value: Int64 = -1;
        while self.at < self.data.count and self.data(self.at) >= 48 and self.data(self.at) <= 57 {
            if value < 0 { value = 0; }
            value = value * 10 + Int64(from: self.data(self.at)) - 48;
            if value > 1000000000 { return -1; }
            self.at = self.at + 1;
        }
        value
    }

    /// One image starting at the cursor.
    mutating func image(options: DecodeOptions) -> Result[RawImage, ImageError] {
        if self.at + 2 > self.data.count or self.data(self.at) != 80 { return .Err(pnmError("missing P1-P7, PF or Pf magic")); }
        let kind = self.data(self.at + 1);
        self.at = self.at + 2;
        if kind == 70 or kind == 102 { return self.floatImage(kind == 70, options); }
        if kind == 55 { return self.pamImage(options); }
        if kind < 49 or kind > 54 { return .Err(pnmError("unknown magic P\(kind)")); }
        let variant = Int64(from: kind) - 48;
        let width = self.number();
        let height = self.number();
        var maxValue: Int64 = 1;
        let bitmap = variant == 1 or variant == 4;
        if not bitmap { maxValue = self.number(); }
        if width <= 0 or height <= 0 { return .Err(pnmError("bad size")); }
        if maxValue <= 0 or maxValue > 65535 { return .Err(pnmError("bad maximum value")); }
        try options.check("pnm", width, height);
        var channels: Int64 = 1;
        if variant == 3 or variant == 6 { channels = 3; }
        // One whitespace byte separates the header from raw data.
        if variant >= 4 {
            if self.at >= self.data.count or not isSpace(self.data(self.at)) { return .Err(pnmError("missing whitespace after the header")); }
            self.at = self.at + 1;
        }
        var layout = PixelLayout.gray8;
        if channels == 3 { layout = .rgb8; }
        if maxValue > 255 {
            layout = .gray16;
            if channels == 3 { layout = .rgb16; }
        }
        if bitmap { return self.bitmap(width, height, variant == 4); }
        if variant <= 3 { return self.plainSamples(width, height, channels, maxValue, layout); }
        self.rawSamples(width, height, channels, maxValue, layout, .none)
    }

    /// PBM: 1 is black. Raw rows are padded to whole bytes.
    mutating func bitmap(width: Int64, height: Int64, raw: Bool) -> Result[RawImage, ImageError] {
        var image = RawImage(width: width, height: height, layout: .gray8);
        var bytes = image.planes(0).bytes;
        image.planes(0).bytes = [];
        if raw {
            let rowBytes = (width + 7) / 8;
            if self.at + rowBytes * height > self.data.count { return .Err(ImageError(kind: .truncated, format: "pnm", message: "pixel data ends early")); }
            for y in 0..<height {
                for x in 0..<width {
                    let b = Int64(from: self.data(self.at + y * rowBytes + x / 8));
                    if ((b >> (7 - x % 8)) & 1) == 0 { bytes(y * width + x) = 255; }
                }
            }
            self.at = self.at + rowBytes * height;
        } else {
            // Plain bits may run together without spaces.
            for i in 0..<(width * height) {
                self.skipSpaceAndComments();
                if self.at >= self.data.count { return .Err(ImageError(kind: .truncated, format: "pnm", message: "pixel data ends early")); }
                let bit = self.data(self.at);
                if bit != 48 and bit != 49 { return .Err(pnmError("bad PBM bit")); }
                if bit == 48 { bytes(i) = 255; }
                self.at = self.at + 1;
            }
        }
        image.planes(0).bytes = bytes;
        .Ok(image)
    }

    mutating func plainSamples(width: Int64, height: Int64, channels: Int64, maxValue: Int64, layout: PixelLayout) -> Result[RawImage, ImageError] {
        var image = RawImage(width: width, height: height, layout: layout);
        var bytes = image.planes(0).bytes;
        image.planes(0).bytes = [];
        let wide = layout.sample == .uint16;
        for i in 0..<(width * height * channels) {
            let v = self.number();
            if v < 0 { return .Err(ImageError(kind: .truncated, format: "pnm", message: "pixel data ends early")); }
            if v > maxValue { return .Err(pnmError("sample above the maximum value")); }
            storeSample(bytes, i, v, maxValue, wide);
        }
        image.planes(0).bytes = bytes;
        .Ok(image)
    }

    /// Raw samples: one byte each up to 255, two big-endian bytes above.
    mutating func rawSamples(width: Int64, height: Int64, channels: Int64, maxValue: Int64, layout: PixelLayout, alpha: AlphaMode) -> Result[RawImage, ImageError] {
        var sampleBytes: Int64 = 1;
        if maxValue > 255 { sampleBytes = 2; }
        let count = width * height * channels;
        if self.at + count * sampleBytes > self.data.count { return .Err(ImageError(kind: .truncated, format: "pnm", message: "pixel data ends early")); }
        var image = RawImage(width: width, height: height, layout: layout);
        image.alpha = alpha;
        var bytes = image.planes(0).bytes;
        image.planes(0).bytes = [];
        let wide = layout.sample == .uint16;
        if maxValue == 255 {
            for i in 0..<count { bytes(i) = self.data(self.at + i); }
        } else {
            for i in 0..<count {
                var v = Int64(from: self.data(self.at + i * sampleBytes));
                if sampleBytes == 2 { v = (v << 8) | Int64(from: self.data(self.at + i * 2 + 1)); }
                if v > maxValue { v = maxValue; }
                storeSample(bytes, i, v, maxValue, wide);
            }
        }
        self.at = self.at + count * sampleBytes;
        image.planes(0).bytes = bytes;
        .Ok(image)
    }

    /// PAM: a header of named fields up to ENDHDR.
    mutating func pamImage(options: DecodeOptions) -> Result[RawImage, ImageError] {
        var width: Int64 = -1;
        var height: Int64 = -1;
        var depth: Int64 = -1;
        var maxValue: Int64 = -1;
        loop {
            let key = self.word();
            if key == "" { return .Err(ImageError(kind: .truncated, format: "pnm", message: "PAM header ends early")); }
            if key == "ENDHDR" { break; }
            if key == "WIDTH" { width = self.number(); }
            else if key == "HEIGHT" { height = self.number(); }
            else if key == "DEPTH" { depth = self.number(); }
            else if key == "MAXVAL" { maxValue = self.number(); }
            else if key == "TUPLTYPE" { self.skipLine(); }
            else { return .Err(pnmError("unknown PAM header field \(key)")); }
        }
        // ENDHDR ends its line.
        self.skipLine();
        if width <= 0 or height <= 0 or depth < 1 or depth > 4 or maxValue < 1 or maxValue > 65535 { return .Err(pnmError("bad PAM header")); }
        try options.check("pnm", width, height);
        var channels = ChannelOrder.gray;
        if depth == 2 { channels = .grayAlpha; }
        if depth == 3 { channels = .rgb; }
        if depth == 4 { channels = .rgba; }
        var sample = SampleType.uint8;
        if maxValue > 255 { sample = .uint16; }
        var alpha = AlphaMode.none;
        if depth == 2 or depth == 4 { alpha = .straight; }
        // The tuple type only names the channels; BLACKANDWHITE's 1 is white
        // (unlike PBM), which scaling by MAXVAL 1 already gives.
        self.rawSamples(width, height, depth, maxValue, PixelLayout(channels: channels, sample: sample), alpha)
    }

    /// PFM: three or one little- or big-endian floats per pixel, rows bottom
    /// to top. The scale's sign gives the byte order.
    mutating func floatImage(color: Bool, options: DecodeOptions) -> Result[RawImage, ImageError] {
        let width = self.number();
        let height = self.number();
        let scale = self.word();
        if width <= 0 or height <= 0 or scale == "" { return .Err(pnmError("bad PFM header")); }
        try options.check("pnm", width, height);
        if self.at >= self.data.count { return .Err(ImageError(kind: .truncated, format: "pnm", message: "pixel data ends early")); }
        self.at = self.at + 1;
        let little = scale.bytes.count > 0 and scale.bytes(0) == 45;
        var channels: Int64 = 1;
        var order = ChannelOrder.gray;
        if color {
            channels = 3;
            order = .rgb;
        }
        let rowBytes = width * channels * 4;
        if self.at + rowBytes * height > self.data.count { return .Err(ImageError(kind: .truncated, format: "pnm", message: "pixel data ends early")); }
        var image = RawImage(width: width, height: height, layout: PixelLayout(channels: order, sample: .float32));
        var bytes = image.planes(0).bytes;
        image.planes(0).bytes = [];
        for y in 0..<height {
            let source = self.at + (height - 1 - y) * rowBytes;
            for i in 0..<(width * channels) {
                for k in 0..<4 {
                    var from = source + i * 4 + k;
                    if not little { from = source + i * 4 + 3 - k; }
                    bytes(y * rowBytes + i * 4 + k) = self.data(from);
                }
            }
        }
        self.at = self.at + rowBytes * height;
        image.planes(0).bytes = bytes;
        .Ok(image)
    }
}

/// Stores sample `i`, scaled from `maxValue` to 255 or 65535.
func storeSample(mutating bytes: Array[UInt8], i: Int64, v: Int64, maxValue: Int64, wide: Bool) {
    if wide {
        let scaled = (v * 65535 + maxValue / 2) / maxValue;
        bytes(i * 2) = UInt8(truncating: scaled);
        bytes(i * 2 + 1) = UInt8(truncating: scaled >> 8);
        return;
    }
    bytes(i) = UInt8(truncating: (v * 255 + maxValue / 2) / maxValue);
}

func appendText(mutating out: Array[UInt8], text: String) {
    for b in text.bytes { out.append(b); }
}

/// P5 or P6 for gray and RGB, P7 for alpha, PF or Pf for floats.
func encodePnm(image: RawImage) -> Array[UInt8] {
    let plane = image.planes(0);
    let layout = plane.layout;
    let width = image.width;
    let height = image.height;
    let channels = layout.channels.count;
    var out: [UInt8] = [];
    if layout.sample == .float32 {
        var magic = "Pf";
        if channels == 3 { magic = "PF"; }
        appendText(out, "\(magic)\n\(width) \(height)\n-1.0\n");
        // Little endian (negative scale), bottom row first.
        let rowBytes = width * channels * 4;
        var y = height - 1;
        while y >= 0 {
            for i in 0..<rowBytes { out.append(plane.bytes(y * plane.strideBytes + i)); }
            y = y - 1;
        }
        return out;
    }
    let wide = layout.sample == .uint16;
    var maxValue: Int64 = 255;
    if wide { maxValue = 65535; }
    if layout.channels.hasAlpha {
        var tuple = "GRAYSCALE_ALPHA";
        if channels == 4 { tuple = "RGB_ALPHA"; }
        appendText(out, "P7\nWIDTH \(width)\nHEIGHT \(height)\nDEPTH \(channels)\nMAXVAL \(maxValue)\nTUPLTYPE \(tuple)\nENDHDR\n");
    } else {
        var magic = "P5";
        if channels == 3 { magic = "P6"; }
        appendText(out, "\(magic)\n\(width) \(height)\n\(maxValue)\n");
    }
    let rowBytes = width * channels * layout.sample.bytes;
    for y in 0..<height {
        let start = y * plane.strideBytes;
        if not wide {
            for i in 0..<rowBytes { out.append(plane.bytes(start + i)); }
            continue;
        }
        // Big endian.
        var i: Int64 = 0;
        while i < rowBytes {
            out.append(plane.bytes(start + i + 1));
            out.append(plane.bytes(start + i));
            i = i + 2;
        }
    }
    out
}
