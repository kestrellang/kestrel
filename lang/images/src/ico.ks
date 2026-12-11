module images

// Windows ICO and CUR: a directory of images at several sizes, each a PNG
// or a BMP without its file header (whose height counts an extra 1-bit
// AND mask giving transparency).

/// The ICO format (cursors too). Each entry decodes as its own image,
/// largest first, so `decode` returns the biggest size.
public struct IcoFormat: ImageFormat {
    public init() {}

    public var name: String { "ico" }
    public var extensions: Array[String] { ["ico", "cur"] }

    public func matches(header: Array[UInt8]) -> Bool {
        header.count >= 6 and header(0) == 0 and header(1) == 0 and (header(2) == 1 or header(2) == 2) and header(3) == 0 and (header(4) != 0 or header(5) != 0)
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { IcoDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool { false }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout { .rgba8 }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        .Err(unsupported("ico", "ICO encoding is not implemented yet"))
    }
}

/// One directory entry.
struct IcoEntry {
    let width: Int64;
    let height: Int64;
    let bitCount: Int64;
    let offset: Int64;
    let size: Int64;
}

/// Buffers the file until every entry's data has arrived, then decodes
/// the entries through the PNG and BMP decoders.
struct IcoDecoder: ImageDecoder {
    let options: DecodeOptions;
    var data: Array[UInt8];
    var entries: Array[IcoEntry];
    /// Where the last entry's data ends; 0 until the directory is read.
    var end: Int64;
    var done: Bool;

    init(options options: DecodeOptions) {
        self.options = options;
        self.data = [];
        self.entries = [];
        self.end = 0;
        self.done = false;
    }

    mutating func write(input: Array[UInt8], mutating into sink: any ImageSink) -> Result[DecodeStatus, ImageError] {
        if self.done { return .Ok(.done); }
        self.data.append(contentsOf: input);
        if self.end == 0 {
            let read = try self.readDirectory();
            if not read { return .Ok(.needsInput); }
        }
        if self.data.count < self.end { return .Ok(.needsInput); }
        try self.decodeEntries(into: sink);
        self.done = true;
        .Ok(.done)
    }

    mutating func finish(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if not self.done { return .Err(truncated("ico")); }
        .Ok(())
    }

    /// Reads the directory once it has arrived, sorting entries largest
    /// first (then deepest), the one viewers show.
    mutating func readDirectory() -> Result[Bool, ImageError] {
        if self.data.count < 6 { return .Ok(false); }
        let count = readUInt16LE(self.data, 4);
        if self.data.count < 6 + count * 16 { return .Ok(false); }
        var entries: [IcoEntry] = [];
        var end: Int64 = 6 + count * 16;
        for i in 0..<count {
            let at = 6 + i * 16;
            // 0 stands for 256.
            var width = Int64(from: self.data(at));
            var height = Int64(from: self.data(at + 1));
            if width == 0 { width = 256; }
            if height == 0 { height = 256; }
            let entry = IcoEntry(width: width, height: height, bitCount: readUInt16LE(self.data, at + 6), offset: readUInt32LE(self.data, at + 12), size: readUInt32LE(self.data, at + 8));
            if entry.size <= 0 or entry.offset < 6 + count * 16 { return .Err(corrupt("ico", "bad directory entry")); }
            if entry.offset + entry.size > end { end = entry.offset + entry.size; }
            entries.append(entry);
        }
        self.entries = entries.sorted(by: { a, b in a.width * a.height > b.width * b.height or (a.width * a.height == b.width * b.height and a.bitCount > b.bitCount) });
        self.end = end;
        .Ok(true)
    }

    mutating func decodeEntries(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        var index: Int64 = 0;
        for entry in self.entries {
            var bytes: [UInt8] = [];
            bytes.reserveCapacity(entry.size);
            for i in entry.offset..<(entry.offset + entry.size) { bytes.append(self.data(i)); }
            let image = try decodeIcoEntry(bytes, self.options);
            deliverImage(image, index, sink);
            index = index + 1;
        }
        .Ok(())
    }
}

/// Decodes one entry's bytes: a whole PNG, or a headerless BMP.
func decodeIcoEntry(bytes: Array[UInt8], options: DecodeOptions) -> Result[RawImage, ImageError] {
    if bytes.count >= 8 and bytes(0) == 0x89 and bytes(1) == 0x50 {
        return decodeOne(PngFormat(), bytes, options);
    }
    if bytes.count < 40 { return .Err(corrupt("ico", "entry too short")); }
    let headerSize = readUInt32LE(bytes, 0);
    let width = signed32(readUInt32LE(bytes, 4));
    // The stored height covers the image and its AND mask.
    let height = signed32(readUInt32LE(bytes, 8)) / 2;
    let bpp = readUInt16LE(bytes, 14);
    if headerSize < 40 or headerSize > bytes.count or width <= 0 or height <= 0 { return .Err(corrupt("ico", "bad bitmap header")); }
    var colors = readUInt32LE(bytes, 32);
    if bpp <= 8 and (colors == 0 or colors > (1 << bpp)) { colors = 1 << bpp; }
    if bpp > 8 { colors = 0; }
    let paletteBytes = colors * 4;
    let xorStride = ((width * bpp + 31) / 32) * 4;
    let pixels = headerSize + paletteBytes;
    if pixels + xorStride * height > bytes.count { return .Err(truncated("ico")); }

    // Rebuild a BMP file: a file header, then a 40-byte info header with
    // the real height. 32-bit entries carry alpha, declared as bit fields.
    var file: [UInt8] = [66, 77];
    var extra: Int64 = 0;
    if bpp == 32 { extra = 16; }
    let offset = 14 + 40 + extra + paletteBytes;
    appendUInt32LE(file, offset + xorStride * height);
    appendUInt32LE(file, 0);
    appendUInt32LE(file, offset);
    for i in 0..<40 { file.append(bytes(i)); }
    file(14) = UInt8(truncating: 40);
    file(15) = UInt8(truncating: 0);
    file(16) = UInt8(truncating: 0);
    file(17) = UInt8(truncating: 0);
    file(22) = UInt8(truncating: height);
    file(23) = UInt8(truncating: height >> 8);
    file(24) = UInt8(truncating: height >> 16);
    file(25) = UInt8(truncating: height >> 24);
    if bpp == 32 {
        file(30) = UInt8(truncating: 6);
        appendUInt32LE(file, 0x00FF0000);
        appendUInt32LE(file, 0x0000FF00);
        appendUInt32LE(file, 0x000000FF);
        appendUInt32LE(file, 0xFF000000);
    }
    for i in headerSize..<(pixels + xorStride * height) { file.append(bytes(i)); }
    let decoded = try decodeOne(BmpFormat(), file, options);
    if bpp == 32 { return .Ok(decoded); }
    applyAndMask(decoded, bytes, pixels + xorStride * height, width, height)
}

/// Adds the AND mask's transparency (a set bit is transparent) to an
/// opaque bitmap. A missing mask leaves the image opaque.
func applyAndMask(image: RawImage, bytes: Array[UInt8], start: Int64, width: Int64, height: Int64) -> Result[RawImage, ImageError] {
    var rgba = try image.converted(layout: .rgba8, options: ConversionOptions());
    rgba.alpha = .straight;
    let stride = ((width + 31) / 32) * 4;
    if start + stride * height > bytes.count { return .Ok(rgba); }
    var pixels = rgba.planes(0).bytes;
    rgba.planes(0).bytes = [];
    for y in 0..<height {
        // Mask rows are bottom-up, like the bitmap.
        let row = start + (height - 1 - y) * stride;
        for x in 0..<width {
            let bit = (Int64(from: bytes(row + x / 8)) >> (7 - x % 8)) & 1;
            if bit == 1 { pixels((y * width + x) * 4 + 3) = 0; }
        }
    }
    rgba.planes(0).bytes = pixels;
    .Ok(rgba)
}

/// Decodes a whole file holding one image with `format`.
func decodeOne(format: any ImageFormat, bytes: Array[UInt8], options: DecodeOptions) -> Result[RawImage, ImageError] {
    var decoder = format.makeDecoder(options);
    var sink: any ImageSink = CollectingSink(only: 0);
    let _ = try decoder.write(bytes, into: sink);
    try decoder.finish(into: sink);
    guard let .Some(collected) = sink as? CollectingSink else { return .Err(corrupt("ico", "lost the decoded image")); }
    if collected.images.count == 0 { return .Err(corrupt("ico", "an entry holds no image")); }
    .Ok(collected.images(0))
}

/// Sends a whole decoded image to `sink` as image `index`: begin, every
/// plane in one piece, end. For decoders that read the whole file first.
public func deliverImage(image: RawImage, index: Int64, mutating sink: any ImageSink) {
    var planes: [PlaneInfo] = [];
    for p in image.planes { planes.append(PlaneInfo(width: p.width, height: p.height, layout: p.layout)); }
    let info = ImageInfo(width: image.width, height: image.height, planes: planes, color: image.color, alpha: image.alpha, orientation: image.orientation, frame: image.frame, metadata: image.metadata);
    if sink.beginImage(index, info) != .decode {
        sink.endImage(index, image.metadata);
        return;
    }
    for i in 0..<image.planes.count {
        let p = image.planes(i);
        sink.receive(i, Rect(x: 0, y: 0, width: p.width, height: p.height), p.bytes, p.strideBytes);
    }
    sink.endImage(index, image.metadata);
}
