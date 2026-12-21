module images.exr

import images.(ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, PixelLayout, ChannelOrder, SampleType, ColorInfo, AlphaMode, RawImage, deliverImage, halfToFloat)

// OpenEXR: scanline and tiled images, single or multi-part, with every
// lossless compression plus PXR24 and B44. Each image part decodes to
// 32-bit float RGB(A) or gray(+alpha) with premultiplied alpha.

/// How `ExrFormat` compresses when writing.
public enum ExrCompression {
    case none
    case rle
    /// zlib, one line per chunk.
    case zips
    /// zlib, 16 lines per chunk (the usual choice).
    case zip
}

/// How `ExrFormat` stores samples when writing.
public enum ExrPixelType {
    /// 16-bit floats, the usual choice for color.
    case half
    /// 32-bit floats, lossless for `F32` images.
    case float
}

/// OpenEXR. Decodes scanline and tiled parts (level 0 of mipmaps) with
/// NONE, RLE, ZIPS, ZIP, PIZ, PXR24, B44 and B44A compression; encodes
/// scanline images uncompressed, RLE, ZIPS or ZIP.
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(ExrFormat());
/// let render = try RawImage.load(path: "beauty.exr", formats: formats);   // rgbaF32
/// let bytes = try ExrFormat(compression: .zip, pixelType: .half).encode(render, EncodeOptions());
/// ```
public struct ExrFormat: ImageFormat {
    public var compression: ExrCompression;
    public var pixelType: ExrPixelType;

    public init(compression compression: ExrCompression = .zip, pixelType pixelType: ExrPixelType = .float) {
        self.compression = compression;
        self.pixelType = pixelType;
    }

    public var name: String { "exr" }
    public var extensions: Array[String] { ["exr"] }

    public func matches(header: Array[UInt8]) -> Bool {
        header.count >= 4 and header(0) == 118 and header(1) == 47 and header(2) == 49 and header(3) == 1
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { ExrDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool {
        let c = layout.channels;
        layout.sample == .float32 and (c == .gray or c == .grayAlpha or c == .rgb or c == .rgba)
    }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout {
        var channels = ChannelOrder.rgb;
        if layout.channels == .gray { channels = .gray; }
        if layout.channels == .grayAlpha { channels = .grayAlpha; }
        if layout.channels.hasAlpha and channels == .rgb { channels = .rgba; }
        PixelLayout(channels: channels, sample: .float32)
    }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        if not image.isInterleaved or not self.canEncode(image.layout) {
            return .Err(ImageError(kind: .layoutMismatch, format: "exr", message: "EXR writes float32 gray or RGB, with or without alpha, not \(image.layout.description)"));
        }
        .Ok(encodeExr(image, self.compression, self.pixelType))
    }
}

/// Buffers the file and decodes every image part in `finish`.
struct ExrDecoder: ImageDecoder {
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
        let images = try decodeExr(self.data, self.options);
        for i in 0..<images.count { deliverImage(images(i), i, sink); }
        .Ok(())
    }
}

/// One part's header.
struct ExrHeader {
    var channels: Array[ExrChannel];
    var compression: Int64;
    var xMin: Int64;
    var yMin: Int64;
    var xMax: Int64;
    var yMax: Int64;
    var tiled: Bool;
    var deep: Bool;
    var tileWidth: Int64;
    var tileHeight: Int64;
    /// 0 one level, 1 mipmap, 2 ripmap.
    var levelMode: Int64;
    var roundUp: Bool;
    /// -1 when the header doesn't say.
    var chunkCount: Int64;

    init() {
        self.channels = [];
        self.compression = -1;
        self.xMin = 0;
        self.yMin = 0;
        self.xMax = -1;
        self.yMax = -1;
        self.tiled = false;
        self.deep = false;
        self.tileWidth = 0;
        self.tileHeight = 0;
        self.levelMode = 0;
        self.roundUp = false;
        self.chunkCount = -1;
    }

    var width: Int64 { self.xMax - self.xMin + 1 }
    var height: Int64 { self.yMax - self.yMin + 1 }
}

/// A cursor over the file.
struct ExrReader {
    let data: Array[UInt8];
    var at: Int64;

    func has(n: Int64) -> Bool { self.at + n <= self.data.count }

    mutating func int32() -> Result[Int64, ImageError] {
        if not self.has(4) { return .Err(truncated()); }
        var v = readUInt32(self.data, self.at);
        if v >= 2147483648 { v = v - 4294967296; }
        self.at = self.at + 4;
        .Ok(v)
    }

    mutating func uint64() -> Result[Int64, ImageError] {
        if not self.has(8) { return .Err(truncated()); }
        let low = readUInt32(self.data, self.at);
        let high = readUInt32(self.data, self.at + 4);
        self.at = self.at + 8;
        if high >= 2147483648 { return .Err(exrError("offset out of range")); }
        .Ok((high << 32) | low)
    }

    /// A null-terminated string.
    mutating func text() -> Result[String, ImageError] {
        var bytes: [UInt8] = [];
        loop {
            if not self.has(1) { return .Err(truncated()); }
            let b = self.data(self.at);
            self.at = self.at + 1;
            if b == 0 { break; }
            bytes.append(b);
        }
        .Ok(String(fromUtf8Lossy: bytes))
    }
}

func truncated() -> ImageError { ImageError(kind: .truncated, format: "exr", message: "file ends early") }

/// Reads one header's attributes up to its terminating null byte.
func readHeader(mutating reader: ExrReader, tiledFlag: Bool) -> Result[ExrHeader, ImageError] {
    var header = ExrHeader();
    header.tiled = tiledFlag;
    var sawWindow = false;
    loop {
        let name = try reader.text();
        if name == "" { break; }
        let kind = try reader.text();
        let size = try reader.int32();
        if size < 0 or not reader.has(size) { return .Err(truncated()); }
        let start = reader.at;
        let end = start + size;
        if name == "channels" and kind == "chlist" {
            var channels = ExrReader(data: reader.data, at: start);
            loop {
                let channelName = try channels.text();
                if channelName == "" { break; }
                let pixelType = try channels.int32();
                if not channels.has(4) { return .Err(truncated()); }
                let linear = channels.data(channels.at) != 0;
                channels.at = channels.at + 4;
                let xs = try channels.int32();
                let ys = try channels.int32();
                if pixelType < 0 or pixelType > 2 or xs < 1 or ys < 1 { return .Err(exrError("bad channel \(channelName)")); }
                header.channels.append(ExrChannel(name: channelName, pixelType: pixelType, xSampling: xs, ySampling: ys, linear: linear));
                if channels.at > end { return .Err(exrError("channel list overruns its attribute")); }
            }
        } else if name == "compression" and size >= 1 {
            header.compression = Int64(from: reader.data(start));
        } else if name == "dataWindow" and size >= 16 {
            var window = ExrReader(data: reader.data, at: start);
            header.xMin = try window.int32();
            header.yMin = try window.int32();
            header.xMax = try window.int32();
            header.yMax = try window.int32();
            sawWindow = true;
        } else if name == "tiles" and size >= 9 {
            header.tileWidth = readUInt32(reader.data, start);
            header.tileHeight = readUInt32(reader.data, start + 4);
            let mode = Int64(from: reader.data(start + 8));
            header.levelMode = mode & 15;
            header.roundUp = ((mode >> 4) & 1) == 1;
        } else if name == "type" {
            // Attribute strings carry no terminating null.
            let storage = String(fromUtf8Lossy: reader.data(start..<end).toOwned());
            header.tiled = storage == "tiledimage" or storage == "deeptile";
            header.deep = storage == "deepscanline" or storage == "deeptile";
        } else if name == "chunkCount" and size >= 4 {
            header.chunkCount = readUInt32(reader.data, start);
        }
        reader.at = end;
    }
    if not sawWindow or header.width <= 0 or header.height <= 0 { return .Err(exrError("missing or empty data window")); }
    if header.channels.count == 0 { return .Err(exrError("no channels")); }
    if header.tiled and (header.tileWidth <= 0 or header.tileHeight <= 0 or header.levelMode > 2) { return .Err(exrError("bad tile description")); }
    .Ok(header)
}

/// Lines per chunk for each compression.
func linesPerChunk(compression: Int64) -> Int64 {
    match compression {
        0 => 1,
        1 => 1,
        2 => 1,
        3 => 16,
        4 => 32,
        5 => 16,
        6 => 32,
        7 => 32,
        8 => 32,
        9 => 256,
        _ => 1
    }
}

/// floor or ceil of log2(n).
func log2(n: Int64, roundUp: Bool) -> Int64 {
    var k: Int64 = 0;
    while (1 << (k + 1)) <= n { k = k + 1; }
    if roundUp and (1 << k) < n { k = k + 1; }
    k
}

func levelSize(size: Int64, level: Int64, roundUp: Bool) -> Int64 {
    var s = size >> level;
    if roundUp and (s << level) < size { s = s + 1; }
    if s < 1 { s = 1; }
    s
}

func tilesAcross(size: Int64, tile: Int64) -> Int64 { (size + tile - 1) / tile }

/// How many chunks (and offset table entries) a part has.
func chunkCount(header: ExrHeader) -> Int64 {
    if header.chunkCount >= 0 { return header.chunkCount; }
    if not header.tiled { return tilesAcross(header.height, linesPerChunk(header.compression)); }
    let w = header.width;
    let h = header.height;
    if header.levelMode == 0 { return tilesAcross(w, header.tileWidth) * tilesAcross(h, header.tileHeight); }
    if header.levelMode == 1 {
        var larger = w;
        if h > larger { larger = h; }
        let levels = log2(larger, header.roundUp) + 1;
        var total: Int64 = 0;
        for l in 0..<levels { total = total + tilesAcross(levelSize(w, l, header.roundUp), header.tileWidth) * tilesAcross(levelSize(h, l, header.roundUp), header.tileHeight); }
        return total;
    }
    let levelsX = log2(w, header.roundUp) + 1;
    let levelsY = log2(h, header.roundUp) + 1;
    var total: Int64 = 0;
    for ly in 0..<levelsY {
        for lx in 0..<levelsX { total = total + tilesAcross(levelSize(w, lx, header.roundUp), header.tileWidth) * tilesAcross(levelSize(h, ly, header.roundUp), header.tileHeight); }
    }
    total
}

/// Which channels become the output, by index into the header's list, and
/// the output layout. R, G, B (and A) win, then Y (and A), then a single
/// channel, then the first layer with R, G and B.
struct ExrSelection {
    let sources: Array[Int64];
    let layout: PixelLayout;
    let alpha: Bool;
}

func findChannel(channels: Array[ExrChannel], name: String) -> Int64 {
    for i in 0..<channels.count {
        if channels(i).name == name { return i; }
    }
    return -1;
}

func selectChannels(channels: Array[ExrChannel]) -> Result[ExrSelection, ImageError] {
    var prefixes: [String] = [""];
    for channel in channels {
        let bytes = channel.name.bytes;
        if bytes.count > 2 and bytes(bytes.count - 2) == 46 and bytes(bytes.count - 1) == 82 {
            var prefix: [UInt8] = [];
            for i in 0..<(bytes.count - 1) { prefix.append(bytes(i)); }
            prefixes.append(String(fromUtf8Lossy: prefix));
        }
    }
    for prefix in prefixes {
        let r = findChannel(channels, "\(prefix)R");
        let g = findChannel(channels, "\(prefix)G");
        let b = findChannel(channels, "\(prefix)B");
        let a = findChannel(channels, "\(prefix)A");
        if r >= 0 and g >= 0 and b >= 0 {
            if a >= 0 { return .Ok(ExrSelection(sources: [r, g, b, a], layout: .rgbaF32, alpha: true)); }
            return .Ok(ExrSelection(sources: [r, g, b], layout: PixelLayout(channels: .rgb, sample: .float32), alpha: false));
        }
        let y = findChannel(channels, "\(prefix)Y");
        if y >= 0 and findChannel(channels, "\(prefix)RY") < 0 {
            if a >= 0 { return .Ok(ExrSelection(sources: [y, a], layout: PixelLayout(channels: .grayAlpha, sample: .float32), alpha: true)); }
            return .Ok(ExrSelection(sources: [y], layout: PixelLayout(channels: .gray, sample: .float32), alpha: false));
        }
        if prefix == "" and findChannel(channels, "RY") >= 0 {
            return .Err(ImageError(kind: .unsupported, format: "exr", message: "luminance/chroma (RY, BY) images"));
        }
    }
    if channels.count == 1 { return .Ok(ExrSelection(sources: [0], layout: PixelLayout(channels: .gray, sample: .float32), alpha: false)); }
    if channels.count == 2 and channels(0).name == "A" { return .Ok(ExrSelection(sources: [1, 0], layout: PixelLayout(channels: .grayAlpha, sample: .float32), alpha: true)); }
    .Err(ImageError(kind: .unsupported, format: "exr", message: "no R, G and B or Y channels to show"))
}

func decodeExr(data: Array[UInt8], options: DecodeOptions) -> Result[Array[RawImage], ImageError] {
    if data.count < 8 or not ExrFormat().matches(data) { return .Err(exrError("missing OpenEXR magic number")); }
    let flags = readUInt32(data, 4);
    if (flags & 255) != 2 { return .Err(ImageError(kind: .unsupported, format: "exr", message: "OpenEXR version \(flags & 255)")); }
    let tiledFlag = (flags & 512) != 0;
    let multipart = (flags & 4096) != 0;
    var reader = ExrReader(data: data, at: 8);
    var headers: [ExrHeader] = [];
    if multipart {
        loop {
            if not reader.has(1) { return .Err(truncated()); }
            if data(reader.at) == 0 {
                reader.at = reader.at + 1;
                break;
            }
            headers.append(try readHeader(reader, false));
        }
    } else {
        headers.append(try readHeader(reader, tiledFlag));
        if (flags & 2048) != 0 { headers(0).deep = true; }
    }
    // Every part's offset table, in part order.
    var tables: [Array[Int64]] = [];
    for header in headers {
        let count = chunkCount(header);
        if count <= 0 or not reader.has(count * 8) { return .Err(truncated()); }
        var offsets: [Int64] = [];
        for _ in 0..<count { offsets.append(try reader.uint64()); }
        tables.append(offsets);
    }
    var images: [RawImage] = [];
    for p in 0..<headers.count {
        let header = headers(p);
        if header.deep { continue; }
        images.append(try decodePart(data, header, tables(p), multipart, options));
    }
    if images.count == 0 { return .Err(ImageError(kind: .unsupported, format: "exr", message: "deep images")); }
    .Ok(images)
}

func decodePart(data: Array[UInt8], header: ExrHeader, offsets: Array[Int64], multipart: Bool, options: DecodeOptions) -> Result[RawImage, ImageError] {
    let width = header.width;
    let height = header.height;
    try options.check("exr", width, height);
    let compression = header.compression;
    if compression < 0 or compression > 7 {
        return .Err(ImageError(kind: .unsupported, format: "exr", message: "compression \(compressionName(compression))"));
    }
    let selection = try selectChannels(header.channels);
    for source in selection.sources {
        let channel = header.channels(source);
        if channel.xSampling != 1 or channel.ySampling != 1 { return .Err(ImageError(kind: .unsupported, format: "exr", message: "subsampled channel \(channel.name)")); }
    }
    var image = RawImage(width: width, height: height, layout: selection.layout);
    image.color = ColorInfo.linearSrgb;
    if selection.alpha { image.alpha = .premultiplied; }
    var out = image.planes(0).bytes;
    image.planes(0).bytes = [];
    let outChannels = selection.sources.count;
    // Every half's float bits, so the per-sample work is one lookup.
    var halves: [UInt32] = [];
    halves.reserveCapacity(65536);
    for h in 0..<65536 { halves.append(halfToFloat(UInt16(truncating: h)).bitPattern); }

    for offset in offsets {
        var reader = ExrReader(data: data, at: offset);
        if multipart { let _ = try reader.int32(); }
        var block = ExrBlock(x: header.xMin, y: 0, width: width, height: 0);
        if header.tiled {
            let tileX = try reader.int32();
            let tileY = try reader.int32();
            let levelX = try reader.int32();
            let levelY = try reader.int32();
            if levelX != 0 or levelY != 0 {
                let _ = try reader.int32();
                continue;
            }
            let x = tileX * header.tileWidth;
            let y = tileY * header.tileHeight;
            if tileX < 0 or tileY < 0 or x >= width or y >= height { return .Err(exrError("tile (\(tileX), \(tileY)) is outside the image")); }
            var w = header.tileWidth;
            if x + w > width { w = width - x; }
            var h = header.tileHeight;
            if y + h > height { h = height - y; }
            block = ExrBlock(x: header.xMin + x, y: header.yMin + y, width: w, height: h);
        } else {
            let y = try reader.int32();
            if y < header.yMin or y > header.yMax { return .Err(exrError("chunk line \(y) is outside the image")); }
            var h = linesPerChunk(compression);
            if y + h > header.yMax + 1 { h = header.yMax + 1 - y; }
            block = ExrBlock(x: header.xMin, y: y, width: width, height: h);
        }
        let size = try reader.int32();
        if size < 0 or not reader.has(size) { return .Err(truncated()); }
        let expected = blockBytes(header.channels, block);
        // A chunk that didn't get smaller is stored as it is, and read in place.
        if size == expected or compression == 0 {
            if size != expected { return .Err(exrError("chunk holds \(size) bytes, expected \(expected)")); }
            scatter(data, reader.at, header.channels, block, selection.sources, out, header, outChannels, halves);
            continue;
        }
        let bytes = try uncompress(data, reader.at, reader.at + size, compression, header.channels, block, expected);
        if bytes.count != expected { return .Err(exrError("chunk decodes to \(bytes.count) bytes, expected \(expected)")); }
        scatter(bytes, 0, header.channels, block, selection.sources, out, header, outChannels, halves);
    }
    image.planes(0).bytes = out;
    .Ok(image)
}

func compressionName(compression: Int64) -> String {
    match compression {
        8 => "DWAA",
        9 => "DWAB",
        10 => "HTJ2K",
        11 => "HTJ2K",
        _ => "\(compression)"
    }
}

/// The chunk stored in data[start..<end], uncompressed.
func uncompress(data: Array[UInt8], start: Int64, end: Int64, compression: Int64, channels: Array[ExrChannel], block: ExrBlock, expected: Int64) -> Result[Array[UInt8], ImageError] {
    match compression {
        1 => undoRle(data, start, end, expected),
        2 => undoZip(data, start, end, expected),
        3 => undoZip(data, start, end, expected),
        4 => undoPiz(data, start, end, channels, block, expected),
        5 => undoPxr24(data, start, end, channels, block, expected),
        _ => undoB44(data, start, end, channels, block, expected)
    }
}

/// Copies the selected channels' samples from an uncompressed chunk
/// (starting at `start` in `bytes`) into the float output. Reads and
/// writes in place, assuming a little-endian host like the file.
func scatter(bytes: Array[UInt8], start: Int64, channels: Array[ExrChannel], block: ExrBlock, sources: Array[Int64], mutating out: Array[UInt8], header: ExrHeader, outChannels: Int64, halfTable: Array[UInt32]) {
    // Which output component each channel feeds, or -1.
    var target = Array[Int64](repeating: -1, count: channels.count);
    for k in 0..<sources.count { target(sources(k)) = k; }
    let width = header.width;
    var at = start;
    let source = bytes.asUnsafeSlice().pointer;
    out.ensureUnique();
    let destination = out.asUnsafeSlice().pointer.cast[UInt32]();
    let stride = outChannels;
    for y in block.y..<(block.y + block.height) {
        for c in 0..<channels.count {
            let channel = channels(c);
            if floorModulo(y, channel.ySampling) != 0 { continue; }
            let n = channelSize(channel, block).0;
            let size = channel.bytes;
            let k = target(c);
            if k < 0 {
                at = at + n * size;
                continue;
            }
            if at + n * size > bytes.count { return; }
            let row = (y - header.yMin) * width + (block.x - header.xMin);
            let first = destination.offset(by: row * stride + k);
            if channel.pixelType == 1 {
                let halves = source.offset(by: at).cast[UInt16]();
                for x in 0..<n { unsafe first.offset(by: x * stride).write(halfTable(Int64(from: unsafe halves.offset(by: x).read()))); }
            } else if channel.pixelType == 2 {
                let floats = source.offset(by: at).cast[UInt32]();
                for x in 0..<n { unsafe first.offset(by: x * stride).write(unsafe floats.offset(by: x).read()); }
            } else {
                let integers = source.offset(by: at).cast[UInt32]();
                for x in 0..<n { unsafe first.offset(by: x * stride).write(Float32(rounding: unsafe integers.offset(by: x).read()).bitPattern); }
            }
            at = at + n * size;
        }
    }
}
