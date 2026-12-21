module images.dds

import images.(ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, PixelLayout, ChannelOrder, SampleType, ColorInfo, AlphaMode, RawImage, deliverImage, halfToFloat)

// DirectDraw Surface: a header (plus a DX10 header for DXGI formats), then
// every array element or cube face with its mipmap chain. Each element or
// face (each slice of a volume) decodes as one image at full size.

/// How `DdsFormat` stores pixels when writing.
@derive(Equatable)
public enum DdsCompression {
    /// Uncompressed BGRA, BGR, luminance or luminance+alpha.
    case none
    /// BC1 (DXT1): 4 bits per pixel, 1-bit alpha.
    case bc1
    /// BC3 (DXT5): 8 bits per pixel with smooth alpha.
    case bc3
    /// BC4 (ATI1): one channel.
    case bc4
    /// BC5 (ATI2): two channels (red and green), as for normal maps.
    case bc5
}

/// DirectDraw Surface textures. Decodes BC1 to BC7 (BC4/BC5 signed and
/// BC6H to floats), legacy bit-mask formats and common DXGI formats,
/// including cube maps, arrays and volumes (level 0 of each).
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(DdsFormat());
/// let texture = try Image[Rgba8].load(path: "rock.dds", formats: formats);
/// let bytes = try DdsFormat(compression: .bc3).encode(texture.toRaw(), EncodeOptions());
/// ```
public struct DdsFormat: ImageFormat {
    public var compression: DdsCompression;

    public init(compression compression: DdsCompression = .none) { self.compression = compression; }

    public var name: String { "dds" }
    public var extensions: Array[String] { ["dds"] }

    public func matches(header: Array[UInt8]) -> Bool {
        header.count >= 4 and header(0) == 68 and header(1) == 68 and header(2) == 83 and header(3) == 32
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { DdsDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool {
        match self.compression {
            .none => layout == .gray8 or layout == .grayAlpha8 or layout == .rgb8 or layout == .rgba8,
            .bc1 => layout == .rgba8 or layout == .rgb8,
            .bc3 => layout == .rgba8 or layout == .rgb8,
            .bc4 => layout == .gray8,
            .bc5 => layout == .rgb8 or layout == .rgba8
        }
    }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout {
        match self.compression {
            .bc4 => .gray8,
            .bc5 => .rgb8,
            .none => {
                if layout.channels == .gray { return .gray8; }
                if layout.channels == .grayAlpha { return .grayAlpha8; }
                if layout.channels.hasAlpha { return .rgba8; }
                .rgb8
            },
            _ => .rgba8
        }
    }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        if not image.isInterleaved or not self.canEncode(image.layout) {
            return .Err(ImageError(kind: .layoutMismatch, format: "dds", message: "DDS can't write \(image.layout.description) with this compression"));
        }
        if image.width > 65535 or image.height > 65535 {
            return .Err(ImageError(kind: .limitExceeded, format: "dds", message: "image too large for DDS"));
        }
        .Ok(encodeDds(image, self.compression))
    }
}

func ddsError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "dds", message: message) }
func ddsUnsupported(message: String) -> ImageError { ImageError(kind: .unsupported, format: "dds", message: message) }

/// Buffers the file and decodes it in `finish`.
struct DdsDecoder: ImageDecoder {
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
        let images = try decodeDds(self.data, self.options);
        for i in 0..<images.count { deliverImage(images(i), i, sink); }
        .Ok(())
    }
}

/// How the pixels are stored.
struct DdsPixels {
    /// 0 bit masks, 1..10 BC1, BC2, BC3, BC4, BC4 signed, BC5, BC5 signed,
    /// BC6H, BC6H signed, BC7; 20 floats; 21 16-bit unsigned integers.
    var kind: Int64;
    var bits: Int64;
    var masks: Array[Int64];
    var luminance: Bool;
    var alphaOnly: Bool;
    /// For floats and 16-bit integers: channels stored, and bytes each.
    var channels: Int64;
    var sampleBytes: Int64;
    var premultiplied: Bool;
    var srgb: Bool;

    init(kind kind: Int64) {
        self.kind = kind;
        self.bits = 0;
        self.masks = [0, 0, 0, 0];
        self.luminance = false;
        self.alphaOnly = false;
        self.channels = 0;
        self.sampleBytes = 0;
        self.premultiplied = false;
        self.srgb = false;
    }

    var isBlock: Bool { self.kind >= 1 and self.kind <= 10 }

    var blockBytes: Int64 {
        if self.kind == 1 or self.kind == 4 or self.kind == 5 { 8 } else { 16 }
    }

    var bytesPerPixel: Int64 {
        if self.kind == 0 { self.bits / 8 } else { self.channels * self.sampleBytes }
    }
}

func masksFormat(bits: Int64, r: Int64, g: Int64, b: Int64, a: Int64) -> DdsPixels {
    var p = DdsPixels(kind: 0);
    p.bits = bits;
    p.masks = [r, g, b, a];
    p
}

func floatFormat(channels: Int64, sampleBytes: Int64) -> DdsPixels {
    var p = DdsPixels(kind: 20);
    p.channels = channels;
    p.sampleBytes = sampleBytes;
    p
}

func fourCC(text: String) -> Int64 {
    let b = text.bytes;
    Int64(from: b(0)) | (Int64(from: b(1)) << 8) | (Int64(from: b(2)) << 16) | (Int64(from: b(3)) << 24)
}

/// The legacy pixel format at byte 76.
func legacyPixels(data: Array[UInt8]) -> Result[DdsPixels, ImageError] {
    let flags = uint32At(data, 80);
    let code = uint32At(data, 84);
    let bits = uint32At(data, 88);
    let r = uint32At(data, 92);
    let g = uint32At(data, 96);
    let b = uint32At(data, 100);
    let a = uint32At(data, 104);
    if (flags & 4) != 0 {
        if code == fourCC("DXT1") { return .Ok(DdsPixels(kind: 1)); }
        if code == fourCC("DXT2") or code == fourCC("DXT3") {
            var p = DdsPixels(kind: 2);
            p.premultiplied = code == fourCC("DXT2");
            return .Ok(p);
        }
        if code == fourCC("DXT4") or code == fourCC("DXT5") {
            var p = DdsPixels(kind: 3);
            p.premultiplied = code == fourCC("DXT4");
            return .Ok(p);
        }
        if code == fourCC("ATI1") or code == fourCC("BC4U") { return .Ok(DdsPixels(kind: 4)); }
        if code == fourCC("BC4S") { return .Ok(DdsPixels(kind: 5)); }
        if code == fourCC("ATI2") or code == fourCC("BC5U") { return .Ok(DdsPixels(kind: 6)); }
        if code == fourCC("BC5S") { return .Ok(DdsPixels(kind: 7)); }
        // D3DFMT codes stored as numbers.
        if code == 36 {
            var p = DdsPixels(kind: 21);
            p.channels = 4;
            p.sampleBytes = 2;
            return .Ok(p);
        }
        if code == 111 { return .Ok(floatFormat(1, 2)); }
        if code == 112 { return .Ok(floatFormat(2, 2)); }
        if code == 113 { return .Ok(floatFormat(4, 2)); }
        if code == 114 { return .Ok(floatFormat(1, 4)); }
        if code == 115 { return .Ok(floatFormat(2, 4)); }
        if code == 116 { return .Ok(floatFormat(4, 4)); }
        return .Err(ddsUnsupported("FourCC \(code)"));
    }
    if bits != 8 and bits != 16 and bits != 24 and bits != 32 { return .Err(ddsUnsupported("\(bits)-bit pixels")); }
    var alpha: Int64 = 0;
    if (flags & 3) != 0 { alpha = a; }
    var p = masksFormat(bits, r, g, b, alpha);
    if (flags & 131072) != 0 {
        p.luminance = true;
        // Pillow writes 32-bit masks for 8 and 16-bit luminance; masks past
        // the pixel's bits mean the usual layout (luminance, then alpha).
        let fits = (1 << bits) - 1;
        if (r & fits) != r or r == 0 {
            p.masks(0) = fits;
            if alpha != 0 { p.masks(0) = 255; }
        }
        if alpha != 0 and (alpha & fits) != alpha { p.masks(3) = fits & 0xff00; }
        return .Ok(p);
    }
    if (flags & 64) == 0 and (flags & 512) == 0 {
        if (flags & 2) == 0 { return .Err(ddsUnsupported("pixel format flags \(flags)")); }
        p.alphaOnly = true;
        p.masks = [0, 0, 0, a];
    }
    .Ok(p)
}

/// DXGI formats from the DX10 header.
func dxgiPixels(format: Int64) -> Result[DdsPixels, ImageError] {
    var p = DdsPixels(kind: 0);
    match format {
        70 => { p.kind = 1; },
        71 => { p.kind = 1; },
        72 => { p.kind = 1; p.srgb = true; },
        73 => { p.kind = 2; },
        74 => { p.kind = 2; },
        75 => { p.kind = 2; p.srgb = true; },
        76 => { p.kind = 3; },
        77 => { p.kind = 3; },
        78 => { p.kind = 3; p.srgb = true; },
        79 => { p.kind = 4; },
        80 => { p.kind = 4; },
        81 => { p.kind = 5; },
        82 => { p.kind = 6; },
        83 => { p.kind = 6; },
        84 => { p.kind = 7; },
        94 => { p.kind = 8; },
        95 => { p.kind = 8; },
        96 => { p.kind = 9; },
        97 => { p.kind = 10; },
        98 => { p.kind = 10; },
        99 => { p.kind = 10; p.srgb = true; },
        27 => { p = masksFormat(32, 255, 65280, 16711680, 4278190080); },
        28 => { p = masksFormat(32, 255, 65280, 16711680, 4278190080); },
        29 => { p = masksFormat(32, 255, 65280, 16711680, 4278190080); p.srgb = true; },
        87 => { p = masksFormat(32, 16711680, 65280, 255, 4278190080); },
        91 => { p = masksFormat(32, 16711680, 65280, 255, 4278190080); p.srgb = true; },
        88 => { p = masksFormat(32, 16711680, 65280, 255, 0); },
        93 => { p = masksFormat(32, 16711680, 65280, 255, 0); p.srgb = true; },
        24 => { p = masksFormat(32, 1023, 1047552, 1072693248, 3221225472); },
        49 => { p = masksFormat(16, 255, 65280, 0, 0); },
        61 => { p = masksFormat(8, 255, 0, 0, 0); p.luminance = true; },
        65 => { p = masksFormat(8, 0, 0, 0, 255); p.alphaOnly = true; },
        56 => { p = masksFormat(16, 65535, 0, 0, 0); p.luminance = true; },
        85 => { p = masksFormat(16, 63488, 2016, 31, 0); },
        86 => { p = masksFormat(16, 31744, 992, 31, 32768); },
        115 => { p = masksFormat(16, 3840, 240, 15, 61440); },
        11 => { p = DdsPixels(kind: 21); p.channels = 4; p.sampleBytes = 2; },
        35 => { p = DdsPixels(kind: 21); p.channels = 2; p.sampleBytes = 2; },
        10 => { p = floatFormat(4, 2); },
        34 => { p = floatFormat(2, 2); },
        54 => { p = floatFormat(1, 2); },
        2 => { p = floatFormat(4, 4); },
        6 => { p = floatFormat(3, 4); },
        16 => { p = floatFormat(2, 4); },
        41 => { p = floatFormat(1, 4); },
        _ => { return .Err(ddsUnsupported("DXGI format \(format)")); }
    }
    .Ok(p)
}

/// Bytes of one mip level's surface.
func surfaceBytes(pixels: DdsPixels, width: Int64, height: Int64) -> Int64 {
    if pixels.isBlock {
        var bw = (width + 3) / 4;
        var bh = (height + 3) / 4;
        if bw < 1 { bw = 1; }
        if bh < 1 { bh = 1; }
        return bw * bh * pixels.blockBytes;
    }
    width * pixels.bytesPerPixel * height
}

func halve(n: Int64) -> Int64 {
    if n > 1 { return n / 2; }
    1
}

func decodeDds(data: Array[UInt8], options: DecodeOptions) -> Result[Array[RawImage], ImageError] {
    if data.count < 128 { return .Err(ImageError(kind: .truncated, format: "dds", message: "header ends early")); }
    if not DdsFormat().matches(data) or uint32At(data, 4) != 124 { return .Err(ddsError("not a DDS header")); }
    let headerFlags = uint32At(data, 8);
    let height = uint32At(data, 12);
    let width = uint32At(data, 16);
    var depth = uint32At(data, 24);
    var levels = uint32At(data, 28);
    if (headerFlags & 131072) == 0 or levels < 1 { levels = 1; }
    let caps2 = uint32At(data, 112);
    if width <= 0 or height <= 0 { return .Err(ddsError("empty image")); }
    try options.check("dds", width, height);
    var at: Int64 = 128;
    var pixels = DdsPixels(kind: 0);
    var elements: Int64 = 1;
    let volume = (caps2 & 2097152) != 0 and depth > 1;
    if not volume { depth = 1; }
    if uint32At(data, 84) == fourCC("DX10") and (uint32At(data, 80) & 4) != 0 {
        if data.count < 148 { return .Err(ImageError(kind: .truncated, format: "dds", message: "DX10 header ends early")); }
        pixels = try dxgiPixels(uint32At(data, 128));
        let misc = uint32At(data, 136);
        elements = uint32At(data, 140);
        if elements < 1 { elements = 1; }
        if (misc & 4) != 0 { elements = elements * 6; }
        if (uint32At(data, 144) & 7) == 2 { pixels.premultiplied = true; }
        at = 148;
    } else {
        pixels = try legacyPixels(data);
        if (caps2 & 512) != 0 {
            // Cube faces present, each its own flag.
            elements = 0;
            for face in 0..<6 {
                if ((caps2 >> (10 + face)) & 1) == 1 { elements = elements + 1; }
            }
            if elements == 0 { elements = 6; }
        }
    }
    var images: [RawImage] = [];
    for _ in 0..<elements {
        var w = width;
        var h = height;
        var d = depth;
        for level in 0..<levels {
            let size = surfaceBytes(pixels, w, h);
            if level == 0 {
                for slice in 0..<d {
                    let start = at + slice * size;
                    if start + size > data.count { return .Err(ImageError(kind: .truncated, format: "dds", message: "pixel data ends early")); }
                    images.append(try decodeSurface(data, start, pixels, w, h));
                }
            }
            at = at + size * d;
            w = halve(w);
            h = halve(h);
            d = halve(d);
        }
    }
    .Ok(images)
}

func outputLayout(pixels: DdsPixels) -> PixelLayout {
    let f32 = SampleType.float32;
    match pixels.kind {
        4 => .gray8,
        5 => PixelLayout(channels: .gray, sample: f32),
        6 => .rgb8,
        7 => PixelLayout(channels: .rgb, sample: f32),
        8 => PixelLayout(channels: .rgb, sample: f32),
        9 => PixelLayout(channels: .rgb, sample: f32),
        20 => {
            if pixels.channels == 1 { return PixelLayout(channels: .gray, sample: f32); }
            if pixels.channels == 4 { return .rgbaF32; }
            PixelLayout(channels: .rgb, sample: f32)
        },
        21 => {
            if pixels.channels == 4 { return .rgba16; }
            .rgb16
        },
        0 => {
            var wide = false;
            for m in pixels.masks {
                if bitCount(m) > 8 { wide = true; }
            }
            var channels = ChannelOrder.rgb;
            if pixels.luminance { channels = .gray; }
            if pixels.masks(3) != 0 {
                if pixels.luminance { channels = .grayAlpha; } else { channels = .rgba; }
            }
            var sample = SampleType.uint8;
            if wide { sample = .uint16; }
            PixelLayout(channels: channels, sample: sample)
        },
        _ => .rgba8
    }
}

func bitCount(mask: Int64) -> Int64 {
    var n: Int64 = 0;
    var m = mask;
    while m != 0 {
        n = n + (m & 1);
        m = m >> 1;
    }
    n
}

func trailingZeros(mask: Int64) -> Int64 {
    if mask == 0 { return 0; }
    var n: Int64 = 0;
    while ((mask >> n) & 1) == 0 { n = n + 1; }
    n
}

func decodeSurface(data: Array[UInt8], start: Int64, pixels: DdsPixels, width: Int64, height: Int64) -> Result[RawImage, ImageError] {
    let layout = outputLayout(pixels);
    var image = RawImage(width: width, height: height, layout: layout);
    if layout.channels.hasAlpha {
        image.alpha = .straight;
        if pixels.premultiplied { image.alpha = .premultiplied; }
    }
    if layout.sample.isFloat { image.color = ColorInfo.linearSrgb; }
    var out = image.planes(0).bytes;
    image.planes(0).bytes = [];
    if pixels.isBlock {
        decodeBlocks(data, start, pixels, width, height, layout, out);
    } else if pixels.kind == 0 {
        decodeMasks(data, start, pixels, width, height, layout, out);
    } else {
        decodeSamples(data, start, pixels, width, height, layout, out);
    }
    image.planes(0).bytes = out;
    .Ok(image)
}

func decodeBlocks(data: Array[UInt8], start: Int64, pixels: DdsPixels, width: Int64, height: Int64, layout: PixelLayout, mutating out: Array[UInt8]) {
    let blocksAcross = (width + 3) / 4;
    let blocksDown = (height + 3) / 4;
    let channels = layout.channels.count;
    let sampleBytes = layout.sample.bytes;
    let kind = pixels.kind;
    var block = BlockPixels();
    var at = start;
    for by in 0..<blocksDown {
        for bx in 0..<blocksAcross {
            match kind {
                1 => colorBlock(data, at, false, block),
                2 => {
                    colorBlock(data, at + 8, true, block);
                    sharpAlpha(data, at, block);
                },
                3 => {
                    colorBlock(data, at + 8, true, block);
                    smoothAlpha(data, at, block, 3, 4);
                },
                4 => smoothAlpha(data, at, block, 0, 4),
                5 => signedAlpha(data, at, block, 0, 4),
                6 => {
                    smoothAlpha(data, at, block, 0, 4);
                    smoothAlpha(data, at + 8, block, 1, 4);
                },
                7 => {
                    signedAlpha(data, at, block, 0, 4);
                    signedAlpha(data, at + 8, block, 1, 4);
                },
                8 => bc6Block(data, at, false, block),
                9 => bc6Block(data, at, true, block),
                _ => bc7Block(data, at, block)
            };
            at = at + pixels.blockBytes;
            for row in 0..<4 {
                let y = by * 4 + row;
                if y >= height { break; }
                for column in 0..<4 {
                    let x = bx * 4 + column;
                    if x >= width { break; }
                    let i = row * 4 + column;
                    let o = (y * width + x) * channels * sampleBytes;
                    for c in 0..<channels {
                        // BC5 has no blue: it stays 0.
                        var v = block.values(i * 4 + c);
                        if (kind == 6 or kind == 7) and c == 2 { v = 0; }
                        if sampleBytes == 1 {
                            out(o + c) = UInt8(truncating: v);
                        } else {
                            for k in 0..<4 { out(o + c * 4 + k) = UInt8(truncating: v >> (8 * k)); }
                        }
                    }
                }
            }
        }
    }
}

/// Integer pixels described by bit masks, each channel scaled to the
/// output's 8 or 16 bits with rounding.
func decodeMasks(data: Array[UInt8], start: Int64, pixels: DdsPixels, width: Int64, height: Int64, layout: PixelLayout, mutating out: Array[UInt8]) {
    let bytes = pixels.bits / 8;
    let wide = layout.sample == .uint16;
    var target: Int64 = 255;
    if wide { target = 65535; }
    // Which masks feed which output channels.
    var sources: [Int64] = [0, 1, 2];
    if layout.channels == .gray { sources = [0]; }
    if layout.channels == .grayAlpha { sources = [0, 3]; }
    if layout.channels == .rgba { sources = [0, 1, 2, 3]; }
    var shifts: [Int64] = [];
    var maxima: [Int64] = [];
    for m in pixels.masks {
        shifts.append(trailingZeros(m));
        maxima.append((1 << bitCount(m)) - 1);
    }
    let channels = sources.count;
    for i in 0..<(width * height) {
        let p = start + i * bytes;
        var v: Int64 = 0;
        for k in 0..<bytes { v = v | (byteAt(data, p + k) << (8 * k)); }
        for c in 0..<channels {
            let s = sources(c);
            let mask = pixels.masks(s);
            var value: Int64 = 0;
            if mask != 0 {
                let raw = (v & mask) >> shifts(s);
                value = (raw * target + maxima(s) / 2) / maxima(s);
            }
            if wide {
                out((i * channels + c) * 2) = UInt8(truncating: value);
                out((i * channels + c) * 2 + 1) = UInt8(truncating: value >> 8);
            } else {
                out(i * channels + c) = UInt8(truncating: value);
            }
        }
    }
}

/// Half or float channels (2 channels gain a zero blue), or 16-bit
/// unsigned integers.
func decodeSamples(data: Array[UInt8], start: Int64, pixels: DdsPixels, width: Int64, height: Int64, layout: PixelLayout, mutating out: Array[UInt8]) {
    let stored = pixels.channels;
    let size = pixels.sampleBytes;
    let channels = layout.channels.count;
    let outBytes = layout.sample.bytes;
    for i in 0..<(width * height) {
        let p = start + i * stored * size;
        for c in 0..<channels {
            let o = (i * channels + c) * outBytes;
            if c >= stored { continue; }
            if pixels.kind == 21 {
                out(o) = data(p + c * 2);
                out(o + 1) = data(p + c * 2 + 1);
                continue;
            }
            var bits: Int64 = 0;
            if size == 2 {
                bits = Int64(from: halfToFloat(UInt16(truncating: uint16At(data, p + c * 2))).bitPattern);
            } else {
                bits = uint32At(data, p + c * 4);
            }
            for k in 0..<4 { out(o + k) = UInt8(truncating: bits >> (8 * k)); }
        }
    }
}
