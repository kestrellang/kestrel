module images.psd

import images.(ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, PixelLayout, ChannelOrder, SampleType, ColorInfo, AlphaMode, RawImage, deliverImage)
import deflate.(Zlib)

// Photoshop documents (PSD) and large documents (PSB): only the merged
// composite at the end of the file, which Photoshop writes unless
// "maximize compatibility" is off. Layers are skipped.

/// Photoshop PSD and PSB files, decode only: the flattened composite in
/// bitmap, grayscale, duotone, indexed, RGB, CMYK or Lab mode at 1, 8, 16
/// or 32 bits, raw, PackBits or ZIP compressed.
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(PsdFormat());
/// let poster = try Image[Rgba8].load(path: "poster.psd", formats: formats);
/// ```
public struct PsdFormat: ImageFormat {
    public init() {}

    public var name: String { "psd" }
    public var extensions: Array[String] { ["psd", "psb"] }

    public func matches(header: Array[UInt8]) -> Bool {
        header.count >= 6 and header(0) == 56 and header(1) == 66 and header(2) == 80 and header(3) == 83 and header(4) == 0 and (header(5) == 1 or header(5) == 2)
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { PsdDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool { false }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout { layout }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        .Err(ImageError(kind: .unsupported, format: "psd", message: "writing PSD isn't supported"))
    }
}

func psdError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "psd", message: message) }
func psdTruncated(message: String) -> ImageError { ImageError(kind: .truncated, format: "psd", message: message) }
func psdUnsupported(message: String) -> ImageError { ImageError(kind: .unsupported, format: "psd", message: message) }

/// Buffers the file and decodes it in `finish`: the composite is last.
struct PsdDecoder: ImageDecoder {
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
        let image = try decodePsd(self.data, self.options);
        deliverImage(image, 0, sink);
        .Ok(())
    }
}

func byteAt(data: Array[UInt8], at: Int64) -> Int64 { Int64(from: data(at)) }
func uint16At(data: Array[UInt8], at: Int64) -> Int64 { (byteAt(data, at) << 8) | byteAt(data, at + 1) }
func uint32At(data: Array[UInt8], at: Int64) -> Int64 { (uint16At(data, at) << 16) | uint16At(data, at + 2) }

/// A cursor over the file that fails instead of reading past its end.
struct Reader {
    let data: Array[UInt8];
    var at: Int64;

    func need(count: Int64, what: String) -> Result[(), ImageError] {
        if count < 0 or self.at + count > self.data.count { return .Err(psdTruncated("\(what) ends early")); }
        .Ok(())
    }

    mutating func u16(what: String) -> Result[Int64, ImageError] {
        try self.need(2, what);
        self.at += 2;
        .Ok(uint16At(self.data, self.at - 2))
    }

    mutating func u32(what: String) -> Result[Int64, ImageError] {
        try self.need(4, what);
        self.at += 4;
        .Ok(uint32At(self.data, self.at - 4))
    }

    /// A section length: 4 bytes, or 8 in PSB where `wide`.
    mutating func length(wide: Bool, what: String) -> Result[Int64, ImageError] {
        if not wide { return self.u32(what); }
        let high = try self.u32(what);
        let low = try self.u32(what);
        if high != 0 { return .Err(psdUnsupported("\(what) over 4 GB")); }
        .Ok(low)
    }
}

/// Facts gathered before the pixels: palette, transparency and metadata.
struct Document {
    var version: Int64;
    var channels: Int64;
    var width: Int64;
    var height: Int64;
    var depth: Int64;
    var mode: Int64;
    var palette: Array[UInt8];
    /// Palette index shown transparent (indexed mode), or -1.
    var transparentIndex: Int64;
    /// Channel holding the composite's transparency, or -1.
    var alphaChannel: Int64;
    /// Alpha channel identifiers (resource 1053), one per extra channel.
    var alphaIdentifiers: Array[Int64];
    /// Whether any alpha channel has a name or identifier (resources 1006,
    /// 1045, 1053), as Photoshop gives saved selections.
    var alphaNamed: Bool;
    /// Layers in the layer info (or Lr16/Lr32), negative when the
    /// composite has transparency.
    var layerCount: Int64;
    var mergedTransparency: Bool;
    /// Whether the composite's colour is stored over white.
    var matted: Bool;
    var image: RawImage;
}

/// The channels each mode's colour takes; the rest are alpha channels.
func colorChannels(mode: Int64) -> Int64 {
    if mode == 3 or mode == 9 { return 3; }
    if mode == 4 { return 4; }
    1
}

func decodePsd(data: Array[UInt8], options: DecodeOptions) -> Result[RawImage, ImageError] {
    if data.count < 26 { return .Err(psdTruncated("header ends early")); }
    if not PsdFormat().matches(data) { return .Err(psdError("not a PSD header")); }
    let version = uint16At(data, 4);
    let channels = uint16At(data, 12);
    let height = uint32At(data, 14);
    let width = uint32At(data, 18);
    let depth = uint16At(data, 22);
    let mode = uint16At(data, 24);
    if channels < 1 or channels > 56 { return .Err(psdError("\(channels) channels")); }
    var limit: Int64 = 30000;
    if version == 2 { limit = 300000; }
    if width > limit or height > limit { return .Err(psdError("\(width) x \(height) is past the format's limit")); }
    try options.check("psd", width, height);
    if depth != 1 and depth != 8 and depth != 16 and depth != 32 { return .Err(psdError("\(depth)-bit samples")); }
    if mode == 7 { return .Err(psdUnsupported("multichannel mode")); }
    if mode != 0 and mode != 1 and mode != 2 and mode != 3 and mode != 4 and mode != 8 and mode != 9 { return .Err(psdError("color mode \(mode)")); }
    if (mode == 0) != (depth == 1) { return .Err(psdError("\(depth)-bit samples in color mode \(mode)")); }
    if mode == 2 and depth != 8 { return .Err(psdError("indexed mode needs 8-bit samples")); }
    if channels < colorChannels(mode) { return .Err(psdError("\(channels) channels for color mode \(mode)")); }
    var doc = Document(version: version, channels: channels, width: width, height: height, depth: depth, mode: mode, palette: [], transparentIndex: -1, alphaChannel: -1, alphaIdentifiers: [], alphaNamed: false, layerCount: 0, mergedTransparency: false, matted: false, image: RawImage(width: 1, height: 1, layout: .gray8));
    var reader = Reader(data: data, at: 26);
    // Colour mode data: the palette for indexed mode.
    let colorLength = try reader.u32("color mode data");
    try reader.need(colorLength, "color mode data");
    if mode == 2 {
        if colorLength < 768 { return .Err(psdError("indexed mode without a palette")); }
        for i in 0..<768 { doc.palette.append(data(reader.at + i)); }
    }
    reader.at += colorLength;
    let resourceLength = try reader.u32("image resources");
    try reader.need(resourceLength, "image resources");
    try readResources(data, reader.at, reader.at + resourceLength, doc);
    reader.at += resourceLength;
    let layerLength = try reader.length(version == 2, "layer and mask information");
    try reader.need(layerLength, "layer and mask information");
    readLayerSection(data, reader.at, reader.at + layerLength, version == 2, doc);
    reader.at += layerLength;
    doc.alphaChannel = transparencyChannel(doc);
    doc.matted = doc.alphaChannel >= 0 and (doc.layerCount < 0 or doc.mergedTransparency or doc.alphaIdentifiers.count > 0);
    let planes = try readPlanes(reader, doc);
    composite(planes, doc)
}

/// Image resources: palette transparency, alpha identifiers, ICC, EXIF,
/// XMP and resolution.
func readResources(data: Array[UInt8], start: Int64, end: Int64, mutating doc: Document) -> Result[(), ImageError] {
    var at = start;
    while at + 12 <= end {
        if uint32At(data, at) != 0x3842494d { return .Err(psdError("image resource without 8BIM")); }
        let id = uint16At(data, at + 4);
        // A Pascal string name padded to an even length.
        var nameLength = byteAt(data, at + 6) + 1;
        if nameLength % 2 == 1 { nameLength += 1; }
        let sizeAt = at + 6 + nameLength;
        if sizeAt + 4 > end { return .Err(psdTruncated("image resource ends early")); }
        let size = uint32At(data, sizeAt);
        let body = sizeAt + 4;
        if size < 0 or body + size > end { return .Err(psdTruncated("image resource ends early")); }
        readResource(data, id, body, size, doc);
        at = body + size + (size % 2);
    }
    .Ok(())
}

func readResource(data: Array[UInt8], id: Int64, body: Int64, size: Int64, mutating doc: Document) {
    match id {
        1047 => {
            if size >= 2 { doc.transparentIndex = uint16At(data, body); }
        },
        1006 => { doc.alphaNamed = true; },
        1045 => { doc.alphaNamed = true; },
        1053 => {
            doc.alphaNamed = true;
            for i in 0..<(size / 4) { doc.alphaIdentifiers.append(uint32At(data, body + i * 4)); }
        },
        1039 => { doc.image.metadata.iccProfile = .Some(copyBytes(data, body, size)); },
        1058 => { doc.image.metadata.exif = .Some(copyBytes(data, body, size)); },
        1060 => {
            let bytes = copyBytes(data, body, size);
            doc.image.metadata.xmp = .Some(String(fromUtf8Lossy: bytes.asSlice()));
        },
        1005 => {
            // Fixed 16.16 pixels per inch (unit 1) or per centimetre (unit 2).
            if size < 16 { return; }
            let horizontal = uint32At(data, body);
            let vertical = uint32At(data, body + 8);
            var perMeter = (horizontal * 10000 / 254 + 32768) >> 16;
            var perMeterV = (vertical * 10000 / 254 + 32768) >> 16;
            if uint16At(data, body + 4) == 2 { perMeter = (horizontal * 100 + 32768) >> 16; }
            if uint16At(data, body + 12) == 2 { perMeterV = (vertical * 100 + 32768) >> 16; }
            if perMeter > 0 and perMeterV > 0 { doc.image.metadata.dotsPerMeter = .Some((perMeter, perMeterV)); }
        },
        _ => ()
    };
}

func copyBytes(data: Array[UInt8], start: Int64, count: Int64) -> Array[UInt8] {
    var out: [UInt8] = [];
    out.reserveCapacity(count);
    for i in 0..<count { out.append(data(start + i)); }
    out
}

/// The layer section only says whether the composite has transparency: a
/// negative layer count (in the layer info, or in the Lr16/Lr32 block that
/// replaces it at 16 and 32 bits), or an Mtrn/Mt16/Mt32 block. Anything
/// malformed here is ignored, since the composite doesn't depend on it.
func readLayerSection(data: Array[UInt8], start: Int64, end: Int64, wide: Bool, mutating doc: Document) {
    var width: Int64 = 4;
    if wide { width = 8; }
    if start + width > end { return; }
    let infoLength = sectionLength(data, start, wide);
    let info = start + width;
    if infoLength >= 2 and info + 2 <= end { doc.layerCount = signed16(uint16At(data, info)); }
    var at = info + infoLength;
    if infoLength % 2 == 1 { at += 1; }
    // Global layer mask info.
    if at + 4 > end { return; }
    at = at + 4 + uint32At(data, at);
    // Tagged blocks: 8BIM or 8B64, key, length, data padded to 4.
    while at + 12 <= end {
        let signature = uint32At(data, at);
        if signature != 0x3842494d and signature != 0x38423634 { return; }
        let key = uint32At(data, at + 4);
        var lengthWidth: Int64 = 4;
        if wide and longLengthKey(key) { lengthWidth = 8; }
        let length = sectionLength(data, at + 8, lengthWidth == 8);
        let body = at + 8 + lengthWidth;
        if length < 0 or body + length > end { return; }
        if key == tag("Mtrn") or key == tag("Mt16") or key == tag("Mt32") { doc.mergedTransparency = true; }
        if (key == tag("Lr16") or key == tag("Lr32")) and length >= 2 { doc.layerCount = signed16(uint16At(data, body)); }
        at = body + ((length + 3) / 4) * 4;
    }
}

func sectionLength(data: Array[UInt8], at: Int64, wide: Bool) -> Int64 {
    if not wide { return uint32At(data, at); }
    if uint32At(data, at) != 0 { return -1; }
    uint32At(data, at + 4)
}

func signed16(v: Int64) -> Int64 {
    if v >= 32768 { return v - 65536; }
    v
}

func tag(text: String) -> Int64 {
    let b = text.bytes;
    (Int64(from: b(0)) << 24) | (Int64(from: b(1)) << 16) | (Int64(from: b(2)) << 8) | Int64(from: b(3))
}

/// PSB tagged blocks whose length is 8 bytes.
func longLengthKey(key: Int64) -> Bool {
    for name in ["LMsk", "Lr16", "Lr32", "Layr", "Mt16", "Mt32", "Mtrn", "Alph", "FMsk", "lnk2", "FEid", "FXid", "PxSD"] {
        if key == tag(name) { return true; }
    }
    false
}

/// Which channel is the composite's transparency: the first extra channel
/// when the layer section says the composite has transparency, otherwise
/// the extra channel whose identifier is 0 (as psd-tools decides). A file
/// with no layers and one unnamed extra channel, as simple writers make,
/// has it as straight alpha; Photoshop names its saved selections, which
/// aren't transparency.
func transparencyChannel(doc: Document) -> Int64 {
    let first = colorChannels(doc.mode);
    if doc.mode == 0 or doc.mode == 2 or doc.channels <= first { return -1; }
    if doc.layerCount < 0 or doc.mergedTransparency { return first; }
    if doc.layerCount == 0 and not doc.alphaNamed and doc.channels == first + 1 { return first; }
    let ids = doc.alphaIdentifiers;
    for i in 0..<ids.count {
        let channel = doc.channels - ids.count + i;
        if ids(i) == 0 and channel >= first { return channel; }
    }
    return -1;
}

/// Every channel's rows, one plane after another, as stored (big-endian).
func readPlanes(mutating reader: Reader, doc: Document) -> Result[Array[UInt8], ImageError] {
    let compression = try reader.u16("image data");
    let data = reader.data;
    let rowBytes = (doc.width * doc.depth + 7) / 8;
    let rows = doc.height * doc.channels;
    let expected = rowBytes * rows;
    match compression {
        0 => {
            try reader.need(expected, "image data");
            .Ok(copyBytes(data, reader.at, expected))
        },
        1 => unpackRows(reader, doc, rowBytes, rows),
        2 => inflatePlanes(data, reader.at, rowBytes, rows, expected, doc.depth, false),
        3 => inflatePlanes(data, reader.at, rowBytes, rows, expected, doc.depth, true),
        _ => .Err(psdError("compression \(compression)"))
    }
}

/// PackBits rows: a table of every row's byte count, then the rows.
func unpackRows(mutating reader: Reader, doc: Document, rowBytes: Int64, rows: Int64) -> Result[Array[UInt8], ImageError] {
    var countWidth: Int64 = 2;
    if doc.version == 2 { countWidth = 4; }
    try reader.need(rows * countWidth, "row byte counts");
    let data = reader.data;
    let table = reader.at;
    var at = table + rows * countWidth;
    var out = Array[UInt8](repeating: 0, count: rowBytes * rows);
    for row in 0..<rows {
        var count = uint16At(data, table + row * 2);
        if countWidth == 4 { count = uint32At(data, table + row * 4); }
        if at + count > data.count { return .Err(psdTruncated("image data ends early")); }
        try unpackRow(data, at, at + count, out, row * rowBytes, rowBytes);
        at += count;
    }
    .Ok(out)
}

/// One PackBits row into `out` at `start`: a count byte n, then n + 1
/// literal bytes (n < 128) or one byte repeated 257 - n times (n > 128);
/// 128 is a no-op.
func unpackRow(data: Array[UInt8], start: Int64, end: Int64, mutating out: Array[UInt8], at: Int64, rowBytes: Int64) -> Result[(), ImageError] {
    var i = start;
    var o = at;
    let stop = at + rowBytes;
    while i < end {
        let n = byteAt(data, i);
        i += 1;
        if n < 128 {
            if i + n + 1 > end or o + n + 1 > stop { return .Err(psdError("PackBits run past the row")); }
            for k in 0..<(n + 1) { out(o + k) = data(i + k); }
            i += n + 1;
            o += n + 1;
        } else if n > 128 {
            if i >= end or o + 257 - n > stop { return .Err(psdError("PackBits run past the row")); }
            let v = data(i);
            for k in 0..<(257 - n) { out(o + k) = v; }
            i += 1;
            o += 257 - n;
        }
    }
    if o != stop { return .Err(psdError("PackBits row is short")); }
    .Ok(())
}

/// ZIP: one zlib stream for all rows. With prediction each row is stored
/// as differences, of bytes at 8 bits, of 16-bit samples at 16 bits, and at
/// 32 bits of bytes after splitting the row's samples into four byte planes.
func inflatePlanes(data: Array[UInt8], start: Int64, rowBytes: Int64, rows: Int64, expected: Int64, depth: Int64, predicted: Bool) -> Result[Array[UInt8], ImageError] {
    var out = match Zlib.decompress(data(start..<data.count)) {
        .Ok(bytes) => bytes,
        .Err(_) => { return .Err(psdError("bad zlib data")); }
    };
    if out.count < expected { return .Err(psdTruncated("ZIP image data is short")); }
    if not predicted { return .Ok(out); }
    if depth == 1 { return .Err(psdError("prediction on 1-bit samples")); }
    var row: [UInt8] = Array[UInt8](repeating: 0, count: rowBytes);
    for r in 0..<rows {
        let base = r * rowBytes;
        if depth == 16 {
            var previous: Int64 = 0;
            for i in 0..<(rowBytes / 2) {
                let v = (previous + uint16At(out, base + i * 2)) & 65535;
                out(base + i * 2) = UInt8(truncating: v >> 8);
                out(base + i * 2 + 1) = UInt8(truncating: v);
                previous = v;
            }
            continue;
        }
        var previous: UInt8 = 0;
        for i in 0..<rowBytes {
            previous = previous.addWrapping(out(base + i));
            out(base + i) = previous;
        }
        if depth != 32 { continue; }
        // Byte planes back to big-endian samples.
        let samples = rowBytes / 4;
        for i in 0..<samples {
            for k in 0..<4 { row(i * 4 + k) = out(base + k * samples + i); }
        }
        for i in 0..<rowBytes { out(base + i) = row(i); }
    }
    .Ok(out)
}

/// The output layout: gray, RGB or CMYK (bitmap gives gray, indexed and
/// Lab give RGB), plus alpha when a channel holds transparency.
func outputLayout(doc: Document) -> Result[PixelLayout, ImageError] {
    var sample = SampleType.uint8;
    if doc.depth == 16 { sample = .uint16; }
    if doc.depth == 32 {
        if doc.mode != 1 and doc.mode != 3 and doc.mode != 8 { return .Err(psdUnsupported("32-bit samples in color mode \(doc.mode)")); }
        sample = .float32;
    }
    let alpha = doc.alphaChannel >= 0;
    var channels = ChannelOrder.gray;
    if alpha { channels = .grayAlpha; }
    if doc.mode == 3 or doc.mode == 9 or doc.mode == 2 {
        channels = .rgb;
        if alpha or (doc.mode == 2 and doc.transparentIndex >= 0 and doc.transparentIndex < 256) { channels = .rgba; }
    }
    // CMYK has no alpha layout; its alpha is dropped.
    if doc.mode == 4 { channels = .cmyk; }
    .Ok(PixelLayout(channels: channels, sample: sample))
}

func composite(planes: Array[UInt8], doc: Document) -> Result[RawImage, ImageError] {
    let layout = try outputLayout(doc);
    var image = RawImage(width: doc.width, height: doc.height, layout: layout);
    image.metadata = doc.image.metadata;
    if layout.channels.hasAlpha { image.alpha = .straight; }
    if layout.sample.isFloat { image.color = ColorInfo.linearSrgb; }
    var out = image.planes(0).bytes;
    image.planes(0).bytes = [];
    match doc.mode {
        0 => expandBitmap(planes, doc, out),
        2 => expandIndexed(planes, doc, out),
        9 => convertLab(planes, doc, layout.channels.count, out),
        _ => copyChannels(planes, doc, layout.channels.count, out)
    };
    image.planes(0).bytes = out;
    .Ok(image)
}

/// 1-bit: a set bit is black.
func expandBitmap(planes: Array[UInt8], doc: Document, mutating out: Array[UInt8]) {
    let rowBytes = (doc.width + 7) / 8;
    for y in 0..<doc.height {
        for x in 0..<doc.width {
            let bit = (byteAt(planes, y * rowBytes + x / 8) >> (7 - x % 8)) & 1;
            if bit == 0 { out(y * doc.width + x) = 255; }
        }
    }
}

/// The palette holds 256 reds, then 256 greens, then 256 blues.
func expandIndexed(planes: Array[UInt8], doc: Document, mutating out: Array[UInt8]) {
    let channels = out.count / (doc.width * doc.height);
    for i in 0..<(doc.width * doc.height) {
        let index = byteAt(planes, i);
        let o = i * channels;
        out(o) = doc.palette(index);
        out(o + 1) = doc.palette(256 + index);
        out(o + 2) = doc.palette(512 + index);
        if channels == 4 {
            if index == doc.transparentIndex { out(o + 3) = 0; } else { out(o + 3) = 255; }
        }
    }
}

/// Gray, RGB and CMYK samples to interleaved native order. CMYK is stored
/// inverted (255 is no ink). Gray and RGB composites with transparency are
/// stored over white, which is undone.
func copyChannels(planes: Array[UInt8], doc: Document, channels: Int64, mutating out: Array[UInt8]) {
    let bytes = doc.depth / 8;
    let pixels = doc.width * doc.height;
    let planeBytes = pixels * bytes;
    let color = colorChannels(doc.mode);
    for c in 0..<channels {
        var source = c;
        if c >= color { source = doc.alphaChannel; }
        let base = source * planeBytes;
        let invert = doc.mode == 4;
        for i in 0..<pixels {
            let p = base + i * bytes;
            let o = (i * channels + c) * bytes;
            // Big-endian to native.
            for k in 0..<bytes {
                var v = planes(p + bytes - 1 - k);
                if invert { v = 255 - v; }
                out(o + k) = v;
            }
        }
    }
    if doc.matted and (doc.mode == 1 or doc.mode == 3) { removeWhite(doc, channels, out); }
}

/// Colour over white back to straight colour: c = (c + a - 1) / a.
func removeWhite(doc: Document, channels: Int64, mutating out: Array[UInt8]) {
    let pixels = doc.width * doc.height;
    let color = channels - 1;
    if doc.depth == 32 {
        let one: Float32 = 1.0;
        for i in 0..<pixels {
            let a = floatAt(out, (i * channels + color) * 4);
            if a <= 0.0 { continue; }
            for c in 0..<color {
                let o = (i * channels + c) * 4;
                putFloat(out, o, (floatAt(out, o) + a - one) / a);
            }
        }
        return;
    }
    var maximum: Int64 = 255;
    if doc.depth == 16 { maximum = 65535; }
    for i in 0..<pixels {
        let a = sampleAt(out, i * channels + color, doc.depth);
        if a == 0 or a == maximum { continue; }
        for c in 0..<color {
            var v = ((sampleAt(out, i * channels + c, doc.depth) + a - maximum) * maximum + a / 2) / a;
            if v < 0 { v = 0; }
            if v > maximum { v = maximum; }
            putSample(out, i * channels + c, doc.depth, v);
        }
    }
}

/// Native-order sample `index` of 8 or 16 bits.
func sampleAt(data: Array[UInt8], index: Int64, depth: Int64) -> Int64 {
    if depth == 8 { return byteAt(data, index); }
    byteAt(data, index * 2) | (byteAt(data, index * 2 + 1) << 8)
}

func putSample(mutating data: Array[UInt8], index: Int64, depth: Int64, value: Int64) {
    if depth == 8 {
        data(index) = UInt8(truncating: value);
        return;
    }
    data(index * 2) = UInt8(truncating: value);
    data(index * 2 + 1) = UInt8(truncating: value >> 8);
}

func floatAt(data: Array[UInt8], at: Int64) -> Float32 {
    let bits = byteAt(data, at) | (byteAt(data, at + 1) << 8) | (byteAt(data, at + 2) << 16) | (byteAt(data, at + 3) << 24);
    Float32(bitPattern: UInt32(truncating: bits))
}

func putFloat(mutating data: Array[UInt8], at: Int64, value: Float32) {
    let bits = Int64(from: value.bitPattern);
    for k in 0..<4 { data(at + k) = UInt8(truncating: bits >> (8 * k)); }
}

/// CIE L*a*b* (D50, as Photoshop stores it) to sRGB, the way psd-tools
/// does: Lab to XYZ, a Bradford-adapted XYZ D50 to linear sRGB matrix,
/// then the sRGB curve, clamped.
func convertLab(planes: Array[UInt8], doc: Document, channels: Int64, mutating out: Array[UInt8]) {
    let bytes = doc.depth / 8;
    let pixels = doc.width * doc.height;
    let planeBytes = pixels * bytes;
    var maximum: Int64 = 255;
    if bytes == 2 { maximum = 65535; }
    let top = Float64(rounding: maximum);
    let matrix: [Float64] = [3.1338561, -1.6168667, -0.4906146, -0.9787684, 1.9161415, 0.0334540, 0.0719453, -0.2289914, 1.4052427];
    let white: [Float64] = [0.96422, 1.0, 0.82521];
    var f: [Float64] = [0.0, 0.0, 0.0];
    for i in 0..<pixels {
        var lab: [Float64] = [0.0, 0.0, 0.0];
        for c in 0..<3 {
            let p = c * planeBytes + i * bytes;
            var v = byteAt(planes, p);
            if bytes == 2 { v = (v << 8) | byteAt(planes, p + 1); }
            lab(c) = Float64(rounding: v) / top;
        }
        let l = lab(0) * 100.0;
        let a = lab(1) * 255.0 - 128.0;
        let b = lab(2) * 255.0 - 128.0;
        f(1) = (l + 16.0) / 116.0;
        f(0) = f(1) + a / 500.0;
        f(2) = f(1) - b / 200.0;
        var xyz: [Float64] = [0.0, 0.0, 0.0];
        for k in 0..<3 {
            let cube = f(k) * f(k) * f(k);
            var t = (116.0 * f(k) - 16.0) / (24389.0 / 27.0);
            if cube > 216.0 / 24389.0 { t = cube; }
            xyz(k) = t * white(k);
        }
        for c in 0..<3 {
            let linear = matrix(c * 3) * xyz(0) + matrix(c * 3 + 1) * xyz(1) + matrix(c * 3 + 2) * xyz(2);
            var encoded = linear * 12.92;
            if linear > 0.0031308 { encoded = 1.055 * linear.pow(1.0 / 2.4) - 0.055; }
            if encoded < 0.0 { encoded = 0.0; }
            if encoded > 1.0 { encoded = 1.0; }
            putSample(out, i * channels + c, doc.depth, Int64(truncating: encoded * top + 0.5));
        }
        if channels == 4 {
            let p = doc.alphaChannel * planeBytes + i * bytes;
            var v = byteAt(planes, p);
            if bytes == 2 { v = (v << 8) | byteAt(planes, p + 1); }
            putSample(out, i * channels + 3, doc.depth, v);
        }
    }
}
