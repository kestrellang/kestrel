module images.tiff

import images.(halfToFloat, ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, ImageMetadata, PixelLayout, ChannelOrder, SampleType, ColorInfo, AlphaMode, Orientation, RawImage, Plane, deliverImage)

// TIFF 6.0 and BigTIFF: every page of a file, in strips or tiles, chunky
// or planar, little or big endian. Reads the whole file before decoding,
// since a TIFF's directories and data can sit anywhere in it.

/// How `TiffFormat` compresses when encoding.
public enum TiffCompression {
    case none
    /// Deflate (zlib) after horizontal differencing, as libtiff's
    /// `-c zip:p2` writes.
    case deflate
}

/// The TIFF format: decodes TIFF and BigTIFF files (every page); encodes
/// one page, uncompressed or Deflate.
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(TiffFormat());
/// let scan = try Image[Rgb8].load(path: "scan.tif", formats: formats);
/// let pages = try RawImage.loadAll(path: "document.tif", formats: formats);
/// ```
public struct TiffFormat: ImageFormat {
    public var compression: TiffCompression;

    public init(compression compression: TiffCompression = .deflate) { self.compression = compression; }

    public var name: String { "tiff" }
    public var extensions: Array[String] { ["tif", "tiff"] }

    public func matches(header: Array[UInt8]) -> Bool {
        if header.count < 4 { return false; }
        let little = header(0) == 0x49 and header(1) == 0x49 and (header(2) == 42 or header(2) == 43) and header(3) == 0;
        let big = header(0) == 0x4D and header(1) == 0x4D and header(2) == 0 and (header(3) == 42 or header(3) == 43);
        little or big
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { TiffDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool { tiffPhotometric(layout) >= 0 }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout {
        if layout.sample.isFloat {
            if layout.channels.hasAlpha { return .rgbaF32; }
            return PixelLayout(channels: .rgb, sample: .float32);
        }
        if layout.channels == .bgra or layout.channels == .argb {
            if layout.sample.bytes >= 2 { return .rgba16; }
            return .rgba8;
        }
        if layout.channels == .cmyk { return .cmyk8; }
        if layout.sample.bytes >= 2 {
            if layout.channels == .gray { return .gray16; }
            if layout.channels == .grayAlpha { return .grayAlpha16; }
            if layout.channels.hasAlpha { return .rgba16; }
            return .rgb16;
        }
        if layout.channels == .gray { return .gray8; }
        if layout.channels == .grayAlpha { return .grayAlpha8; }
        if layout.channels.hasAlpha { return .rgba8; }
        .rgb8
    }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        if not image.isInterleaved or not self.canEncode(image.layout) {
            return .Err(ImageError(kind: .layoutMismatch, format: "tiff", message: "TIFF can't write \(image.layout.description) directly"));
        }
        .Ok(encodeTiff(image, self.compression, options))
    }
}

func tiffError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "tiff", message: message) }

func tiffUnsupported(message: String) -> ImageError { ImageError(kind: .unsupported, format: "tiff", message: message) }

struct TiffDecoder: ImageDecoder {
    let options: DecodeOptions;
    var data: Array[UInt8];
    var done: Bool;

    init(options options: DecodeOptions) {
        self.options = options;
        self.data = [];
        self.done = false;
    }

    /// Collects input; directories can point anywhere, so decoding waits
    /// for `finish`.
    mutating func write(input: Array[UInt8], mutating into sink: any ImageSink) -> Result[DecodeStatus, ImageError] {
        self.data.append(contentsOf: input);
        .Ok(.needsInput)
    }

    mutating func finish(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if self.done { return .Ok(()); }
        self.done = true;
        let reader = try TiffReader.open(self.data);
        var offset = reader.firstDirectory;
        var index: Int64 = 0;
        // Guard against directory chains that loop.
        var seen: [Int64] = [];
        while offset != 0 {
            if seen.contains(offset) { return .Err(tiffError("directory chain loops")); }
            seen.append(offset);
            let directory = try reader.directory(offset);
            let image = try decodePage(reader, directory, self.options);
            deliverImage(image, index, sink);
            index = index + 1;
            offset = directory.next;
        }
        if index == 0 { return .Err(tiffError("the file holds no images")); }
        .Ok(())
    }
}

/// One directory entry: its type, count and where its value bytes start.
struct TiffEntry {
    let kind: Int64;
    let count: Int64;
    let at: Int64;
}

/// A directory: entries by tag, and the offset of the next directory.
struct TiffDirectory {
    var tags: [Int64: TiffEntry];
    let next: Int64;
}

/// Bytes per value of each field type, or 0 for unknown types.
func typeSize(kind: Int64) -> Int64 {
    if kind == 1 or kind == 2 or kind == 6 or kind == 7 { return 1; }
    if kind == 3 or kind == 8 { return 2; }
    if kind == 4 or kind == 9 or kind == 11 or kind == 13 { return 4; }
    if kind == 5 or kind == 10 or kind == 12 or kind == 16 or kind == 17 or kind == 18 { return 8; }
    0
}

struct TiffReader {
    let data: Array[UInt8];
    let bigEndian: Bool;
    /// BigTIFF: 8-byte offsets and counts.
    let wide: Bool;
    let firstDirectory: Int64;

    static func open(data: Array[UInt8]) -> Result[TiffReader, ImageError] {
        if data.count < 8 { return .Err(ImageError(kind: .truncated, format: "tiff", message: "file too short")); }
        let bigEndian = data(0) == 0x4D;
        var reader = TiffReader(data: data, bigEndian: bigEndian, wide: false, firstDirectory: 0);
        let version = reader.unsigned(2, 2);
        if version == 42 {
            return .Ok(TiffReader(data: data, bigEndian: bigEndian, wide: false, firstDirectory: reader.unsigned(4, 4)));
        }
        if version != 43 or data.count < 16 { return .Err(tiffError("not a TIFF file")); }
        reader = TiffReader(data: data, bigEndian: bigEndian, wide: true, firstDirectory: 0);
        .Ok(TiffReader(data: data, bigEndian: bigEndian, wide: true, firstDirectory: reader.unsigned(8, 8)))
    }

    /// An unsigned integer of `size` bytes at `at`, or 0 past the end.
    func unsigned(at: Int64, size: Int64) -> Int64 {
        if at < 0 or at + size > self.data.count { return 0; }
        var value: Int64 = 0;
        for k in 0..<size {
            let b = Int64(from: self.data(at + k));
            if self.bigEndian { value = (value << 8) | b; } else { value = value | (b << (8 * k)); }
        }
        value
    }

    func directory(offset: Int64) -> Result[TiffDirectory, ImageError] {
        var countSize: Int64 = 2;
        var entrySize: Int64 = 12;
        var pointerSize: Int64 = 4;
        if self.wide {
            countSize = 8;
            entrySize = 20;
            pointerSize = 8;
        }
        let count = self.unsigned(offset, countSize);
        let end = offset + countSize + count * entrySize;
        if offset < 8 or end + pointerSize > self.data.count { return .Err(tiffError("directory past the end of the file")); }
        var tags: [Int64: TiffEntry] = [:];
        for i in 0..<count {
            let at = offset + countSize + i * entrySize;
            let tag = self.unsigned(at, 2);
            let kind = self.unsigned(at + 2, 2);
            let values = self.unsigned(at + 4, pointerSize);
            let size = typeSize(kind);
            if size == 0 { continue; }
            // Small values sit in the entry itself.
            var start = at + 4 + pointerSize;
            if size * values > pointerSize { start = self.unsigned(start, pointerSize); }
            if values < 0 or start < 0 or start + size * values > self.data.count { continue; }
            tags(tag) = TiffEntry(kind: kind, count: values, at: start);
        }
        .Ok(TiffDirectory(tags: tags, next: self.unsigned(end, pointerSize)))
    }

    /// A field's values as integers (rationals give their numerators).
    func values(entry: TiffEntry) -> Array[Int64] {
        let size = typeSize(entry.kind);
        var out: [Int64] = [];
        out.reserveCapacity(entry.count);
        for i in 0..<entry.count {
            var v = self.unsigned(entry.at + i * size, size);
            if entry.kind == 5 or entry.kind == 10 { v = self.unsigned(entry.at + i * 8, 4); }
            // Signed types.
            if entry.kind == 6 and v >= 128 { v = v - 256; }
            if entry.kind == 8 and v >= 32768 { v = v - 65536; }
            if entry.kind == 9 and v >= 2147483648 { v = v - 4294967296; }
            out.append(v);
        }
        out
    }

    /// A rational field's first value.
    func rational(entry: TiffEntry) -> Float64 {
        let numerator = Float64(rounding: self.unsigned(entry.at, 4));
        let denominator = Float64(rounding: self.unsigned(entry.at + 4, 4));
        if denominator == 0.0 { return 0.0; }
        numerator / denominator
    }

    func bytes(entry: TiffEntry) -> Array[UInt8] {
        let size = typeSize(entry.kind) * entry.count;
        var out: [UInt8] = [];
        out.reserveCapacity(size);
        for i in entry.at..<(entry.at + size) { out.append(self.data(i)); }
        out
    }

    func field(directory: TiffDirectory, tag: Int64) -> Array[Int64] {
        guard let .Some(entry) = directory.tags(tag) else { return []; }
        self.values(entry)
    }

    /// A single-valued field, or `fallback` when it's missing.
    func value(directory: TiffDirectory, tag: Int64, fallback: Int64) -> Int64 {
        let all = self.field(directory, tag);
        if all.count == 0 { return fallback; }
        all(0)
    }
}

// Tags.
let tagWidth: Int64 = 256;
let tagHeight: Int64 = 257;
let tagBitsPerSample: Int64 = 258;
let tagCompression: Int64 = 259;
let tagPhotometric: Int64 = 262;
let tagFillOrder: Int64 = 266;
let tagStripOffsets: Int64 = 273;
let tagOrientation: Int64 = 274;
let tagSamplesPerPixel: Int64 = 277;
let tagRowsPerStrip: Int64 = 278;
let tagStripByteCounts: Int64 = 279;
let tagXResolution: Int64 = 282;
let tagYResolution: Int64 = 283;
let tagPlanarConfiguration: Int64 = 284;
let tagResolutionUnit: Int64 = 296;
let tagPredictor: Int64 = 317;
let tagColorMap: Int64 = 320;
let tagTileWidth: Int64 = 322;
let tagTileLength: Int64 = 323;
let tagTileOffsets: Int64 = 324;
let tagTileByteCounts: Int64 = 325;
let tagExtraSamples: Int64 = 338;
let tagSampleFormat: Int64 = 339;
let tagXmp: Int64 = 700;
let tagIccProfile: Int64 = 34675;

/// Everything about a page's pixel storage.
struct PageLayout {
    let width: Int64;
    let height: Int64;
    let bits: Int64;
    let samples: Int64;
    let planar: Bool;
    /// 1 unsigned, 2 signed, 3 float.
    let format: Int64;
    let photometric: Int64;
    let compression: Int64;
    let predictor: Int64;
    let fillOrder: Int64;
    let tiled: Bool;
    /// Strip or tile size in pixels.
    let chunkWidth: Int64;
    let chunkHeight: Int64;
    let offsets: Array[Int64];
    let counts: Array[Int64];

    /// Samples in each chunk's pixels: all of them, or one for planar files.
    var chunkSamples: Int64 {
        if self.planar { return 1; }
        self.samples
    }

    /// Bytes in one row of a chunk.
    func chunkRowBytes() -> Int64 { (self.chunkWidth * self.chunkSamples * self.bits + 7) / 8 }

    /// Bytes in one row of a whole plane.
    func planeRowBytes() -> Int64 { (self.width * self.chunkSamples * self.bits + 7) / 8 }
}

func readLayout(reader: TiffReader, directory: TiffDirectory) -> Result[PageLayout, ImageError] {
    let width = reader.value(directory, tagWidth, 0);
    let height = reader.value(directory, tagHeight, 0);
    if width <= 0 or height <= 0 { return .Err(tiffError("missing or zero image size")); }
    let samples = reader.value(directory, tagSamplesPerPixel, 1);
    let bitsList = reader.field(directory, tagBitsPerSample);
    var bits: Int64 = 1;
    if bitsList.count > 0 { bits = bitsList(0); }
    for b in bitsList {
        if b != bits { return .Err(tiffUnsupported("samples of different sizes")); }
    }
    if samples < 1 or samples > 16 { return .Err(tiffError("bad samples per pixel")); }
    let format = reader.value(directory, tagSampleFormat, 1);
    let validInteger = (format == 1 or format == 2 or format == 4) and (bits == 1 or bits == 2 or bits == 4 or bits == 8 or bits == 10 or bits == 12 or bits == 14 or bits == 16 or bits == 24 or bits == 32);
    let validFloat = format == 3 and (bits == 16 or bits == 24 or bits == 32 or bits == 64);
    if not validInteger and not validFloat { return .Err(tiffUnsupported("\(bits)-bit samples of format \(format)")); }
    var photometric = reader.value(directory, tagPhotometric, -1);
    if photometric < 0 {
        photometric = 1;
        if samples >= 3 { photometric = 2; }
    }
    var tiled = false;
    if let .Some(_) = directory.tags(tagTileWidth) { tiled = true; }
    var chunkWidth = width;
    var chunkHeight = reader.value(directory, tagRowsPerStrip, height);
    var offsets = reader.field(directory, tagStripOffsets);
    var counts = reader.field(directory, tagStripByteCounts);
    if tiled {
        chunkWidth = reader.value(directory, tagTileWidth, 0);
        chunkHeight = reader.value(directory, tagTileLength, 0);
        offsets = reader.field(directory, tagTileOffsets);
        counts = reader.field(directory, tagTileByteCounts);
    }
    if chunkHeight <= 0 or chunkHeight > height { chunkHeight = height; }
    if chunkWidth <= 0 { return .Err(tiffError("bad tile size")); }
    let planar = reader.value(directory, tagPlanarConfiguration, 1) == 2 and samples > 1;
    let layout = PageLayout(width: width, height: height, bits: bits, samples: samples, planar: planar, format: format, photometric: photometric, compression: reader.value(directory, tagCompression, 1), predictor: reader.value(directory, tagPredictor, 1), fillOrder: reader.value(directory, tagFillOrder, 1), tiled: tiled, chunkWidth: chunkWidth, chunkHeight: chunkHeight, offsets: offsets, counts: counts);
    var planes: Int64 = 1;
    if planar { planes = samples; }
    let needed = chunksAcross(layout) * chunksDown(layout) * planes;
    if offsets.count < needed { return .Err(tiffError("missing strip or tile offsets")); }
    .Ok(layout)
}

func chunksAcross(layout: PageLayout) -> Int64 { (layout.width + layout.chunkWidth - 1) / layout.chunkWidth }

func chunksDown(layout: PageLayout) -> Int64 { (layout.height + layout.chunkHeight - 1) / layout.chunkHeight }

func reverseByteBits(b: UInt8) -> UInt8 {
    var v = Int64(from: b);
    var out: Int64 = 0;
    for _ in 0..<8 {
        out = (out << 1) | (v & 1);
        v = v >> 1;
    }
    UInt8(truncating: out)
}

/// Every strip or tile decompressed, unpredicted and placed: one buffer per
/// plane (one in total for chunky files), `planeRowBytes` per row.
func assemblePlanes(reader: TiffReader, layout: PageLayout) -> Result[Array[Array[UInt8]], ImageError] {
    var planeCount: Int64 = 1;
    if layout.planar { planeCount = layout.samples; }
    let rowBytes = layout.planeRowBytes();
    let chunkRowBytes = layout.chunkRowBytes();
    let across = chunksAcross(layout);
    let down = chunksDown(layout);
    var planes: [Array[UInt8]] = [];
    for p in 0..<planeCount {
        var plane = Array[UInt8](repeating: 0, count: rowBytes * layout.height);
        for cy in 0..<down {
            for cx in 0..<across {
                let index = (p * down + cy) * across + cx;
                let offset = layout.offsets(index);
                var count: Int64 = 0;
                if index < layout.counts.count { count = layout.counts(index); }
                // Strips that run off the end keep what's there.
                if offset < 0 or offset >= reader.data.count { count = 0; }
                if offset + count > reader.data.count { count = reader.data.count - offset; }
                var rows = layout.chunkHeight;
                if not layout.tiled and cy * layout.chunkHeight + rows > layout.height { rows = layout.height - cy * layout.chunkHeight; }
                var raw: [UInt8] = [];
                raw.reserveCapacity(count);
                for i in 0..<count { raw.append(reader.data(offset + i)); }
                if layout.fillOrder == 2 {
                    for i in 0..<raw.count { raw(i) = reverseByteBits(raw(i)); }
                }
                var chunk = match decompressChunk(raw, layout.compression, chunkRowBytes * rows) {
                    .Ok(bytes) => bytes,
                    .Err(message) => { return .Err(tiffUnsupported(message)); }
                };
                if layout.predictor == 2 {
                    if layout.bits < 8 or layout.bits % 8 != 0 { return .Err(tiffUnsupported("horizontal differencing of \(layout.bits)-bit samples")); }
                    undoHorizontalPredictor(chunk, layout.chunkWidth, rows, layout.chunkSamples, layout.bits / 8, reader.bigEndian);
                } else if layout.predictor == 3 {
                    if layout.format != 3 { return .Err(tiffError("floating-point predictor on integer samples")); }
                    undoFloatPredictor(chunk, layout.chunkWidth, rows, layout.chunkSamples, layout.bits / 8, reader.bigEndian);
                }
                // Copy the part of the chunk inside the image.
                let x0 = cx * layout.chunkWidth;
                let y0 = cy * layout.chunkHeight;
                var visibleWidth = layout.chunkWidth;
                if x0 + visibleWidth > layout.width { visibleWidth = layout.width - x0; }
                let startByte = (x0 * layout.chunkSamples * layout.bits) / 8;
                let copyBytes = (visibleWidth * layout.chunkSamples * layout.bits + 7) / 8;
                for r in 0..<rows {
                    let y = y0 + r;
                    if y >= layout.height { break; }
                    let target = y * rowBytes + startByte;
                    let source = r * chunkRowBytes;
                    for i in 0..<copyBytes { plane(target + i) = chunk(source + i); }
                }
            }
        }
        planes.append(plane);
    }
    .Ok(planes)
}

/// Reads sample `c` of pixel `x` in row `y` as an unsigned integer (raw
/// bits for floats).
func rawSample(planes: Array[Array[UInt8]], layout: PageLayout, bigEndian: Bool, x: Int64, y: Int64, c: Int64) -> Int64 {
    var plane = 0;
    var index = x * layout.samples + c;
    if layout.planar {
        plane = c;
        index = x;
    }
    let data = planes(plane);
    let row = y * layout.planeRowBytes();
    let bits = layout.bits;
    if bits < 8 {
        let bit = index * bits;
        let byte = Int64(from: data(row + bit / 8));
        return (byte >> (8 - bits - bit % 8)) & ((1 << bits) - 1);
    }
    if bits % 8 != 0 {
        // 10, 12 and 14 bits: packed most significant bit first.
        let bit = index * bits;
        var value: Int64 = 0;
        for k in 0..<bits {
            let at = bit + k;
            value = (value << 1) | ((Int64(from: data(row + at / 8)) >> (7 - at % 8)) & 1);
        }
        return value;
    }
    let bytes = bits / 8;
    let at = row + index * bytes;
    var value: Int64 = 0;
    for k in 0..<bytes {
        let b = Int64(from: data(at + k));
        if bigEndian { value = (value << 8) | b; } else { value = value | (b << (8 * k)); }
    }
    value
}

/// A float sample's value from its raw bits.
func floatSample(raw: Int64, bits: Int64) -> Float32 {
    if bits == 16 { return halfToFloat(UInt16(truncating: raw)); }
    if bits == 24 {
        // 1 sign, 7 exponent (bias 63), 16 mantissa bits.
        let sign = (raw >> 23) & 1;
        let exponent = (raw >> 16) & 0x7F;
        let mantissa = raw & 0xFFFF;
        if exponent == 0 and mantissa == 0 { return Float32(bitPattern: UInt32(truncating: sign << 31)); }
        let widened = (sign << 31) | ((exponent - 63 + 127) << 23) | (mantissa << 7);
        return Float32(bitPattern: UInt32(truncating: widened));
    }
    if bits == 64 { return Float32(rounding: Float64(bitPattern: UInt64(truncating: raw))); }
    Float32(bitPattern: UInt32(truncating: raw))
}

/// Decodes one page to a RawImage.
func decodePage(reader: TiffReader, directory: TiffDirectory, options: DecodeOptions) -> Result[RawImage, ImageError] {
    let layout = try readLayout(reader, directory);
    try options.check("tiff", layout.width, layout.height);
    let photometric = layout.photometric;
    var colorChannels: Int64 = 1;
    if photometric == 2 or photometric == 6 { colorChannels = 3; }
    if photometric == 5 { colorChannels = 4; }
    if photometric == 6 and layout.compression != 1 and layout.compression != 5 and layout.compression != 8 and layout.compression != 32946 and layout.compression != 32773 {
        return .Err(tiffUnsupported("YCbCr with compression \(layout.compression)"));
    }
    if photometric == 6 {
        let subsampling = reader.field(directory, tagYCbCrSubsampling);
        if subsampling.count >= 2 and (subsampling(0) != 1 or subsampling(1) != 1) { return .Err(tiffUnsupported("subsampled YCbCr")); }
    }
    if photometric != 0 and photometric != 1 and photometric != 2 and photometric != 3 and photometric != 5 and photometric != 6 {
        return .Err(tiffUnsupported("photometric interpretation \(photometric)"));
    }
    if layout.samples < colorChannels { return .Err(tiffError("too few samples for the color space")); }
    let colorMap = reader.field(directory, tagColorMap);
    if photometric == 3 and colorMap.count < 3 * (1 << layout.bits) { return .Err(tiffError("missing or short color map")); }
    // The first extra sample is alpha when it says so.
    let extras = reader.field(directory, tagExtraSamples);
    var alpha = AlphaMode.none;
    if layout.samples > colorChannels and extras.count > 0 {
        if extras(0) == 1 { alpha = .premultiplied; }
        if extras(0) == 2 { alpha = .straight; }
    }
    let hasAlpha = alpha != .none;
    let planes = try assemblePlanes(reader, layout);
    var image = makeRawImage(reader, directory, layout, planes, colorMap, hasAlpha);
    image.alpha = alpha;
    image.orientation = tiffOrientation(reader.value(directory, tagOrientation, 1));
    image.metadata = readMetadata(reader, directory);
    .Ok(image)
}

let tagYCbCrSubsampling: Int64 = 530;

/// TIFF's orientation values are EXIF's.
func tiffOrientation(value: Int64) -> Orientation { Orientation(exifValue: value) }

func readMetadata(reader: TiffReader, directory: TiffDirectory) -> ImageMetadata {
    var metadata = ImageMetadata();
    if let .Some(entry) = directory.tags(tagIccProfile) { metadata.iccProfile = .Some(reader.bytes(entry)); }
    if let .Some(entry) = directory.tags(tagXmp) { metadata.xmp = .Some(String(fromUtf8Lossy: reader.bytes(entry))); }
    if let .Some(x) = directory.tags(tagXResolution) {
        if let .Some(y) = directory.tags(tagYResolution) {
            let unit = reader.value(directory, tagResolutionUnit, 2);
            var scale = 0.0;
            if unit == 2 { scale = 1.0 / 0.0254; }
            if unit == 3 { scale = 100.0; }
            if scale > 0.0 {
                metadata.dotsPerMeter = .Some((Int64(truncating: (reader.rational(x) * scale).round()), Int64(truncating: (reader.rational(y) * scale).round())));
            }
        }
    }
    metadata
}

/// The page's pixels in the output layout: 8 or 16-bit integers (other
/// depths scaled), 32-bit floats, palettes expanded, WhiteIsZero inverted,
/// YCbCr converted to RGB.
func makeRawImage(reader: TiffReader, directory: TiffDirectory, layout: PageLayout, planes: Array[Array[UInt8]], colorMap: Array[Int64], hasAlpha: Bool) -> RawImage {
    let photometric = layout.photometric;
    var channels = ChannelOrder.gray;
    if photometric == 2 or photometric == 3 or photometric == 6 { channels = .rgb; }
    if photometric == 5 { channels = .cmyk; }
    if hasAlpha {
        if channels == .gray { channels = .grayAlpha; }
        if channels == .rgb { channels = .rgba; }
    }
    // CMYK has no alpha layout; its extra samples are dropped.
    let alphaKept = hasAlpha and channels != .cmyk;
    var sample = SampleType.uint8;
    if layout.format == 3 { sample = .float32; }
    if layout.format != 3 and layout.bits > 8 and photometric != 3 { sample = .uint16; }
    if photometric == 5 { sample = .uint8; }
    let out = PixelLayout(channels: channels, sample: sample);
    let width = layout.width;
    let height = layout.height;
    var raw = RawImage(width: width, height: height, layout: out);
    var bytes = raw.planes(0).bytes;
    raw.planes(0).bytes = [];
    let outChannels = channels.count;
    var colorCount = outChannels;
    if alphaKept { colorCount = outChannels - 1; }
    let maxValue = (1 << layout.bits) - 1;
    let fast = layout.bits == 8 and not layout.planar and layout.format == 1 and (photometric == 1 or photometric == 2 or photometric == 5) and layout.samples == outChannels;
    if fast {
        // Samples already in the output order.
        let rowBytes = layout.planeRowBytes();
        for y in 0..<height {
            for i in 0..<(width * outChannels) { bytes(y * width * outChannels + i) = planes(0)(y * rowBytes + i); }
        }
        raw.planes(0).bytes = bytes;
        return raw;
    }
    var samples = Array[Int64](repeating: 0, count: layout.samples);
    for y in 0..<height {
        for x in 0..<width {
            for c in 0..<layout.samples { samples(c) = rawSample(planes, layout, reader.bigEndian, x, y, c); }
            let at = (y * width + x) * outChannels;
            if layout.format == 3 {
                var values: [Float32] = [];
                for c in 0..<layout.samples { values.append(floatSample(samples(c), layout.bits)); }
                if photometric == 0 {
                    let one: Float32 = 1.0;
                    values(0) = one - values(0);
                }
                for c in 0..<colorCount { writeFloat(bytes, (at + c) * 4, values(c)); }
                if alphaKept { writeFloat(bytes, (at + colorCount) * 4, values(colorCount)); }
                continue;
            }
            if layout.format == 2 {
                // Signed: shift so the most negative value is 0.
                for c in 0..<layout.samples { samples(c) = samples(c) ^ (1 << (layout.bits - 1)); }
            }
            if photometric == 3 {
                let index = samples(0);
                let entries = 1 << layout.bits;
                for c in 0..<3 { bytes(at + c) = UInt8(truncating: colorMap(c * entries + index) >> 8); }
                if alphaKept { bytes(at + 3) = UInt8(truncating: scaleTo(samples(1), layout.bits, 8)); }
                continue;
            }
            if photometric == 0 { samples(0) = maxValue - samples(0); }
            if photometric == 6 {
                let (r, g, b) = ycbcrToRgb(scaleTo(samples(0), layout.bits, 8), scaleTo(samples(1), layout.bits, 8), scaleTo(samples(2), layout.bits, 8));
                bytes(at) = UInt8(truncating: r);
                bytes(at + 1) = UInt8(truncating: g);
                bytes(at + 2) = UInt8(truncating: b);
                if alphaKept { bytes(at + 3) = UInt8(truncating: scaleTo(samples(3), layout.bits, 8)); }
                continue;
            }
            var count = colorCount;
            if alphaKept { count = count + 1; }
            for c in 0..<count {
                if sample == .uint16 {
                    let v = scaleTo(samples(c), layout.bits, 16);
                    bytes((at + c) * 2) = UInt8(truncating: v);
                    bytes((at + c) * 2 + 1) = UInt8(truncating: v >> 8);
                } else {
                    bytes(at + c) = UInt8(truncating: scaleTo(samples(c), layout.bits, 8));
                }
            }
        }
    }
    raw.planes(0).bytes = bytes;
    raw
}

/// A `bits`-bit value scaled to `target` bits: replicated upward (so the
/// maximum stays the maximum), truncated downward.
func scaleTo(value: Int64, bits: Int64, target: Int64) -> Int64 {
    if bits == target { return value; }
    if bits > target { return value >> (bits - target); }
    let maxIn = (1 << bits) - 1;
    let maxOut = (1 << target) - 1;
    (value * maxOut + maxIn / 2) / maxIn
}

func writeFloat(mutating bytes: Array[UInt8], at: Int64, value: Float32) {
    let bits = Int64(from: value.bitPattern);
    for k in 0..<4 { bytes(at + k) = UInt8(truncating: bits >> (8 * k)); }
}

/// JPEG's full-range YCbCr (TIFF's default coefficients and reference
/// black and white) to RGB.
func ycbcrToRgb(y: Int64, cb: Int64, cr: Int64) -> (Int64, Int64, Int64) {
    let fy = Float64(rounding: y);
    let fb = Float64(rounding: cb - 128);
    let fr = Float64(rounding: cr - 128);
    (clampByte(Int64(truncating: (fy + 1.402 * fr).round())), clampByte(Int64(truncating: (fy - 0.344136 * fb - 0.714136 * fr).round())), clampByte(Int64(truncating: (fy + 1.772 * fb).round())))
}

func clampByte(v: Int64) -> Int64 {
    if v < 0 { return 0; }
    if v > 255 { return 255; }
    v
}
