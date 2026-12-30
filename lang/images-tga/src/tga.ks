module images.tga

import images.(ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, PixelLayout, ChannelOrder, AlphaMode, RawImage, deliverImage)

// Truevision TGA: colormapped (1, 9), true color (2, 10) and gray (3, 11)
// images, raw or run-length encoded, with the TGA 2.0 footer's extension
// area read for its alpha type.

/// Truevision TGA. Encodes gray, gray+alpha, RGB and RGBA, run-length
/// encoded unless `rle` is false.
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(TgaFormat());
/// let texture = try Image[Rgba8].load(path: "grass.tga", formats: formats);
/// let raw = try TgaFormat(rle: false).encode(texture.toRaw(), EncodeOptions());
/// ```
public struct TgaFormat: ImageFormat {
    /// Run-length encode when writing.
    public var rle: Bool;

    public init(rle rle: Bool = true) { self.rle = rle; }

    public var name: String { "tga" }
    public var extensions: Array[String] { ["tga", "tpic", "icb", "vda", "vst"] }

    /// TGA has no magic number, so this checks that the header's fields are
    /// consistent: a known image type, a pixel depth that fits it, a color
    /// map exactly when the type needs one, and a nonzero size.
    public func matches(header: Array[UInt8]) -> Bool {
        if header.count < 18 { return false; }
        let mapType = header(1);
        let kind = Int64(from: header(2) & 7);
        if (header(2) & 240) != 0 or kind == 0 or kind > 3 { return false; }
        if mapType > 1 or (kind == 1) != (mapType == 1) { return false; }
        let mapDepth = header(7);
        if mapType == 1 and mapDepth != 15 and mapDepth != 16 and mapDepth != 24 and mapDepth != 32 { return false; }
        let depth = header(16);
        let fits = match kind {
            1 => depth == 8 or depth == 16,
            2 => depth == 15 or depth == 16 or depth == 24 or depth == 32,
            _ => depth == 8 or depth == 16 or depth == 1
        };
        if not fits or (header(17) & 192) != 0 { return false; }
        readUInt16(header, 12) > 0 and readUInt16(header, 14) > 0
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { TgaDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool {
        layout == .gray8 or layout == .grayAlpha8 or layout == .rgb8 or layout == .rgba8
    }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout {
        if layout.channels == .gray { return .gray8; }
        if layout.channels == .grayAlpha { return .grayAlpha8; }
        if layout.channels.hasAlpha { return .rgba8; }
        .rgb8
    }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        if not image.isInterleaved or not self.canEncode(image.layout) {
            return .Err(ImageError(kind: .layoutMismatch, format: "tga", message: "TGA can't write \(image.layout.description) directly"));
        }
        if image.width > 65535 or image.height > 65535 {
            return .Err(ImageError(kind: .limitExceeded, format: "tga", message: "TGA images are at most 65535 pixels a side"));
        }
        .Ok(encodeTga(image, self.rle))
    }
}

func tgaError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "tga", message: message) }
func tgaTruncated() -> ImageError { ImageError(kind: .truncated, format: "tga", message: "pixel data ends early") }

func readUInt16(data: Array[UInt8], at: Int64) -> Int64 { Int64(from: data(at)) | (Int64(from: data(at + 1)) << 8) }
func readUInt32(data: Array[UInt8], at: Int64) -> Int64 { readUInt16(data, at) | (readUInt16(data, at + 2) << 16) }

/// A 5-bit channel scaled to 8 bits.
func widen5(v: Int64) -> UInt8 { UInt8(truncating: (v << 3) | (v >> 2)) }

/// Buffers the file and decodes it in `finish`, since the footer that
/// says how to read the alpha is at the end.
struct TgaDecoder: ImageDecoder {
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
        let image = try decodeTga(self.data, self.options);
        deliverImage(image, 0, sink);
        .Ok(())
    }
}

/// The TGA 2.0 extension area's alpha type: 0 none, 1 undefined (ignore),
/// 2 undefined (keep), 3 straight, 4 premultiplied; -1 without a footer.
func alphaType(data: Array[UInt8]) -> Int64 {
    let n = data.count;
    if n < 18 + 26 { return -1; }
    let signature = "TRUEVISION-XFILE.";
    let footer = n - 26;
    var i: Int64 = 0;
    for b in signature.bytes {
        if data(footer + 8 + i) != b { return -1; }
        i = i + 1;
    }
    let extension = readUInt32(data, footer);
    if extension == 0 or extension + 495 > footer { return -1; }
    Int64(from: data(extension + 494))
}

/// The header fields the decoder needs.
struct TgaHeader {
    let kind: Int64;
    let rle: Bool;
    let mapFirst: Int64;
    let mapLength: Int64;
    let mapDepth: Int64;
    let width: Int64;
    let height: Int64;
    let depth: Int64;
    let alphaBits: Int64;
    let rightToLeft: Bool;
    let topDown: Bool;
}

func readHeader(data: Array[UInt8]) -> Result[TgaHeader, ImageError] {
    if data.count < 18 { return .Err(ImageError(kind: .truncated, format: "tga", message: "header ends early")); }
    if not TgaFormat().matches(data) { return .Err(tgaError("not a TGA header")); }
    let descriptor = Int64(from: data(17));
    .Ok(TgaHeader(
        kind: Int64(from: data(2) & 7),
        rle: (data(2) & 8) != 0,
        mapFirst: readUInt16(data, 3),
        mapLength: readUInt16(data, 5),
        mapDepth: Int64(from: data(7)),
        width: readUInt16(data, 12),
        height: readUInt16(data, 14),
        depth: Int64(from: data(16)),
        alphaBits: descriptor & 15,
        rightToLeft: (descriptor & 16) != 0,
        topDown: (descriptor & 32) != 0
    ))
}

/// One color of `depth` bits at `at`, as RGBA. 15 and 16-bit colors are
/// ARRRRRGG GGGBBBBB little-endian; the A bit counts only when `alpha`.
func colorAt(data: Array[UInt8], at: Int64, depth: Int64, alpha: Bool) -> (UInt8, UInt8, UInt8, UInt8) {
    if depth <= 16 {
        let v = readUInt16(data, at);
        var a: UInt8 = 255;
        if alpha and (v & 32768) == 0 { a = 0; }
        return (widen5((v >> 10) & 31), widen5((v >> 5) & 31), widen5(v & 31), a);
    }
    var a: UInt8 = 255;
    if depth == 32 { a = data(at + 3); }
    (data(at + 2), data(at + 1), data(at), a)
}

/// Run-length decodes `count` pixels of `bytes` each, in file order.
func unpackRle(data: Array[UInt8], start: Int64, count: Int64, bytes: Int64) -> Result[Array[UInt8], ImageError] {
    let total = count * bytes;
    var out: [UInt8] = [];
    out.reserveCapacity(total);
    var at = start;
    // Packets may cross rows; a last packet that runs past the image is cut.
    while out.count < total {
        if at >= data.count { return .Err(tgaTruncated()); }
        let packet = Int64(from: data(at));
        at = at + 1;
        let run = (packet & 127) + 1;
        if (packet & 128) != 0 {
            if at + bytes > data.count { return .Err(tgaTruncated()); }
            for _ in 0..<run {
                for k in 0..<bytes { out.append(data(at + k)); }
            }
            at = at + bytes;
        } else {
            if at + run * bytes > data.count { return .Err(tgaTruncated()); }
            for k in 0..<(run * bytes) { out.append(data(at + k)); }
            at = at + run * bytes;
        }
    }
    while out.count > total { let _ = out.popLast(); }
    .Ok(out)
}

func decodeTga(data: Array[UInt8], options: DecodeOptions) -> Result[RawImage, ImageError] {
    let header = try readHeader(data);
    try options.check("tga", header.width, header.height);
    let kind = header.kind;
    let declared = alphaType(data);
    // An extension area saying there's no alpha wins over the header.
    let alphaAllowed = declared != 0 and declared != 1;
    var at = 18 + Int64(from: data(0));

    // The color map, as RGBA.
    var palette: [UInt8] = [];
    if data(1) == 1 {
        let entryBytes = (header.mapDepth + 7) / 8;
        if at + header.mapLength * entryBytes > data.count { return .Err(ImageError(kind: .truncated, format: "tga", message: "color map ends early")); }
        for i in 0..<header.mapLength {
            let c = colorAt(data, at + i * entryBytes, header.mapDepth, header.mapDepth == 16 and header.alphaBits > 0);
            palette.append(c.0);
            palette.append(c.1);
            palette.append(c.2);
            palette.append(c.3);
        }
        at = at + header.mapLength * entryBytes;
    }

    let width = header.width;
    let height = header.height;
    if header.depth == 1 {
        if header.rle { return .Err(ImageError(kind: .unsupported, format: "tga", message: "run-length encoded 1-bit images")); }
        return bilevel(data, at, width, height, header);
    }
    let bytes = (header.depth + 7) / 8;
    // Raw pixels are read in place, from `base` on.
    var pixels = data;
    var base = at;
    if header.rle {
        pixels = try unpackRle(data, at, width * height, bytes);
        base = 0;
    } else if at + width * height * bytes > data.count {
        return .Err(tgaTruncated());
    }

    // What each pixel becomes.
    var layout = PixelLayout.rgb8;
    var hasAlpha = false;
    if kind == 3 {
        layout = .gray8;
        hasAlpha = header.depth == 16;
    } else {
        var sourceDepth = header.depth;
        if kind == 1 { sourceDepth = header.mapDepth; }
        hasAlpha = sourceDepth == 32 or (sourceDepth == 16 and header.alphaBits > 0);
    }
    hasAlpha = hasAlpha and alphaAllowed;
    if hasAlpha and declared != 3 and declared != 4 and alphaAllZero(kind, header, pixels, base, width * height, palette, bytes) {
        // Many writers leave an unused alpha zeroed; without an extension
        // area vouching for it, that reads as opaque.
        hasAlpha = false;
    }
    if kind == 3 and hasAlpha { layout = .grayAlpha8; }
    if kind != 3 and hasAlpha { layout = .rgba8; }
    let channels = layout.channels.count;

    var image = RawImage(width: width, height: height, layout: layout);
    if hasAlpha { image.alpha = .straight; }
    if hasAlpha and declared == 4 { image.alpha = .premultiplied; }
    var out = image.planes(0).bytes;
    image.planes(0).bytes = [];
    if kind == 2 and bytes >= 3 {
        // 24 and 32-bit: swap BGR to RGB a row at a time.
        let keep = channels;
        for row in 0..<height {
            let y = destinationY(row, height, header);
            for column in 0..<width {
                let p = base + (row * width + column) * bytes;
                let o = (y * width + destinationX(column, width, header)) * keep;
                out(o) = pixels(p + 2);
                out(o + 1) = pixels(p + 1);
                out(o + 2) = pixels(p);
                if keep == 4 { out(o + 3) = pixels(p + 3); }
            }
        }
        image.planes(0).bytes = out;
        return .Ok(image);
    }
    for i in 0..<(width * height) {
        let x = destinationX(i % width, width, header);
        let y = destinationY(i / width, height, header);
        let o = (y * width + x) * channels;
        let p = base + i * bytes;
        if kind == 3 {
            out(o) = pixels(p);
            if hasAlpha { out(o + 1) = pixels(p + 1); }
            continue;
        }
        let opaque: UInt8 = 255;
        let zero: UInt8 = 0;
        var c = (zero, zero, zero, opaque);
        if kind == 1 {
            var index = Int64(from: pixels(p));
            if bytes == 2 { index = readUInt16(pixels, p); }
            let entry = index - header.mapFirst;
            if entry < 0 or entry >= header.mapLength { return .Err(tgaError("color index \(index) is outside the color map")); }
            c = (palette(entry * 4), palette(entry * 4 + 1), palette(entry * 4 + 2), palette(entry * 4 + 3));
        } else {
            c = colorAt(pixels, p, header.depth, header.alphaBits > 0);
        }
        out(o) = c.0;
        out(o + 1) = c.1;
        out(o + 2) = c.2;
        if hasAlpha { out(o + 3) = c.3; }
    }
    image.planes(0).bytes = out;
    .Ok(image)
}

func destinationX(x: Int64, width: Int64, header: TgaHeader) -> Int64 {
    if header.rightToLeft { return width - 1 - x; }
    x
}

func destinationY(y: Int64, height: Int64, header: TgaHeader) -> Int64 {
    if header.topDown { return y; }
    height - 1 - y
}

/// True when every pixel's alpha is zero.
func alphaAllZero(kind: Int64, header: TgaHeader, pixels: Array[UInt8], base: Int64, count: Int64, palette: Array[UInt8], bytes: Int64) -> Bool {
    for i in 0..<count {
        let p = base + i * bytes;
        if kind == 3 {
            if pixels(p + 1) != 0 { return false; }
        } else if kind == 1 {
            var index = Int64(from: pixels(p));
            if bytes == 2 { index = readUInt16(pixels, p); }
            let entry = index - header.mapFirst;
            if entry >= 0 and entry < header.mapLength and palette(entry * 4 + 3) != 0 { return false; }
        } else if bytes == 4 {
            if pixels(p + 3) != 0 { return false; }
        } else if (pixels(p + 1) & 128) != 0 {
            return false;
        }
    }
    true
}

/// 1-bit gray (Pillow writes these): rows padded to bytes, 1 is white.
func bilevel(data: Array[UInt8], start: Int64, width: Int64, height: Int64, header: TgaHeader) -> Result[RawImage, ImageError] {
    let rowBytes = (width + 7) / 8;
    if start + rowBytes * height > data.count { return .Err(tgaTruncated()); }
    var image = RawImage(width: width, height: height, layout: .gray8);
    var out = image.planes(0).bytes;
    image.planes(0).bytes = [];
    for row in 0..<height {
        let y = destinationY(row, height, header);
        for column in 0..<width {
            let b = data(start + row * rowBytes + column / 8);
            if ((Int64(from: b) >> (7 - column % 8)) & 1) == 1 {
                out(y * width + destinationX(column, width, header)) = 255;
            }
        }
    }
    image.planes(0).bytes = out;
    .Ok(image)
}

func appendUInt16(mutating out: Array[UInt8], v: Int64) {
    out.append(UInt8(truncating: v));
    out.append(UInt8(truncating: v >> 8));
}

/// One row's pixels in file order (BGR, BGRA, gray, gray+alpha).
func fileRow(image: RawImage, y: Int64) -> Array[UInt8] {
    let plane = image.planes(0);
    let channels = plane.layout.channels.count;
    let start = y * plane.strideBytes;
    var row: [UInt8] = [];
    row.reserveCapacity(image.width * channels);
    for x in 0..<image.width {
        let p = start + x * channels;
        if channels < 3 {
            for k in 0..<channels { row.append(plane.bytes(p + k)); }
            continue;
        }
        row.append(plane.bytes(p + 2));
        row.append(plane.bytes(p + 1));
        row.append(plane.bytes(p));
        if channels == 4 { row.append(plane.bytes(p + 3)); }
    }
    row
}

/// Run-length encodes one row; packets don't cross rows (TGA 2.0 asks
/// writers not to).
func appendRleRow(mutating out: Array[UInt8], row: Array[UInt8], bytes: Int64) {
    let count = row.count / bytes;
    var i: Int64 = 0;
    while i < count {
        // A run of at least two identical pixels.
        var run: Int64 = 1;
        while i + run < count and run < 128 and samePixel(row, i, i + run, bytes) { run = run + 1; }
        if run >= 2 {
            out.append(UInt8(truncating: 128 + run - 1));
            for k in 0..<bytes { out.append(row(i * bytes + k)); }
            i = i + run;
            continue;
        }
        // Literal pixels up to the next run of two.
        var literal: Int64 = 1;
        while i + literal < count and literal < 128 {
            if i + literal + 1 < count and samePixel(row, i + literal, i + literal + 1, bytes) { break; }
            literal = literal + 1;
        }
        out.append(UInt8(truncating: literal - 1));
        for k in 0..<(literal * bytes) { out.append(row(i * bytes + k)); }
        i = i + literal;
    }
}

func samePixel(row: Array[UInt8], a: Int64, b: Int64, bytes: Int64) -> Bool {
    for k in 0..<bytes {
        if row(a * bytes + k) != row(b * bytes + k) { return false; }
    }
    true
}

/// Top-to-bottom rows, then a TGA 2.0 extension area giving the alpha type
/// and the footer.
func encodeTga(image: RawImage, rle: Bool) -> Array[UInt8] {
    let layout = image.layout;
    let channels = layout.channels.count;
    let gray = channels < 3;
    let alpha = layout.channels.hasAlpha;
    var kind: Int64 = 2;
    if gray { kind = 3; }
    if rle { kind = kind + 8; }
    var descriptor: Int64 = 32;
    if alpha { descriptor = descriptor | 8; }
    var out: [UInt8] = [0, 0, UInt8(truncating: kind), 0, 0, 0, 0, 0, 0, 0, 0, 0];
    appendUInt16(out, image.width);
    appendUInt16(out, image.height);
    out.append(UInt8(truncating: channels * 8));
    out.append(UInt8(truncating: descriptor));
    for y in 0..<image.height {
        let row = fileRow(image, y);
        if rle { appendRleRow(out, row, channels); } else { out.append(contentsOf: row); }
    }
    let extension = out.count;
    // The extension area: its size (495), zeros, then the alpha type.
    appendUInt16(out, 495);
    for _ in 0..<492 { out.append(0); }
    var alphaKind: UInt8 = 0;
    if alpha { alphaKind = 3; }
    if alpha and image.alpha == .premultiplied { alphaKind = 4; }
    out.append(alphaKind);
    appendUInt16(out, extension);
    appendUInt16(out, extension >> 16);
    for _ in 0..<4 { out.append(0); }
    for b in "TRUEVISION-XFILE.".bytes { out.append(b); }
    out.append(0);
    out
}
