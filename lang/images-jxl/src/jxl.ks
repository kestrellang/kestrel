module images.jxl

import images.(ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, ImageInfo, ImageMetadata, PlaneInfo, PixelLayout, ChannelOrder, SampleType, ColorInfo, AlphaMode, Orientation, RawImage, SinkChoice)

// JPEG XL: a bare codestream (FF 0A) or an ISOBMFF-style container whose
// jxlc box (or jxlp boxes) hold the codestream, next to Exif and XMP boxes.
// The codestream starts with bit-packed headers (SizeHeader, then
// ImageMetadata) read here; decoding the frames isn't supported yet.

/// JPEG XL images. Describes the image (size, bit depth, alpha, color
/// encoding, orientation, EXIF and XMP) through `ImageInfo.probe`;
/// decoding pixels fails as unsupported.
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(JxlFormat());
/// let info = try ImageInfo.probe(path: "photo.jxl", formats: formats);
/// ```
public struct JxlFormat: ImageFormat {
    public init() {}

    public var name: String { "jxl" }
    public var extensions: Array[String] { ["jxl"] }

    public func matches(header: Array[UInt8]) -> Bool {
        if header.count >= 2 and header(0) == 0xff and header(1) == 0x0a { return true; }
        let signature: [UInt8] = [0, 0, 0, 12, 74, 88, 76, 32, 13, 10, 135, 10];
        if header.count < 12 { return false; }
        for i in 0..<12 {
            if header(i) != signature(i) { return false; }
        }
        true
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { JxlDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool { false }
    public func preferredLayout(for layout: PixelLayout) -> PixelLayout { layout }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        .Err(ImageError(kind: .unsupported, format: "jxl", message: "writing JPEG XL isn't supported"))
    }
}

func jxlError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "jxl", message: message) }
func jxlTruncated() -> ImageError { ImageError(kind: .truncated, format: "jxl", message: "headers end early") }

/// Buffers the file; everything happens in `finish`.
struct JxlDecoder: ImageDecoder {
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
        let info = try describeJxl(self.data);
        if sink.beginImage(0, info) == .decode {
            return .Err(ImageError(kind: .unsupported, format: "jxl", message: "JPEG XL pixel decoding isn't supported yet; ImageInfo.probe reads this file's size, layout and metadata"));
        }
        sink.endImage(0, info.metadata);
        .Ok(())
    }
}

func byteAt(data: Array[UInt8], at: Int64) -> Int64 { Int64(from: data(at)) }
func uint32At(data: Array[UInt8], at: Int64) -> Int64 { (byteAt(data, at) << 24) | (byteAt(data, at + 1) << 16) | (byteAt(data, at + 2) << 8) | byteAt(data, at + 3) }

func code(text: String) -> Int64 {
    let b = text.bytes;
    (Int64(from: b(0)) << 24) | (Int64(from: b(1)) << 16) | (Int64(from: b(2)) << 8) | Int64(from: b(3))
}

func slice(data: Array[UInt8], start: Int64, end: Int64) -> Array[UInt8] {
    var out: [UInt8] = [];
    out.reserveCapacity(end - start);
    for i in start..<end { out.append(data(i)); }
    out
}

/// The codestream plus the container's Exif and XMP.
struct Parts {
    var codestream: Array[UInt8];
    var metadata: ImageMetadata;
}

func describeJxl(data: Array[UInt8]) -> Result[ImageInfo, ImageError] {
    var parts = try splitContainer(data);
    let stream = parts.codestream;
    if stream.count < 2 or stream(0) != 0xff or stream(1) != 0x0a { return .Err(jxlError("codestream doesn't start with FF 0A")); }
    var bits = BitReader(data: stream, position: 16);
    let header = try readHeaders(bits);
    var channels = ChannelOrder.rgb;
    if header.gray { channels = .gray; }
    var alpha = AlphaMode.none;
    if header.alpha >= 0 {
        alpha = .straight;
        if header.alpha == 1 { alpha = .premultiplied; }
        channels = .rgba;
        if header.gray { channels = .grayAlpha; }
    }
    var sample = SampleType.uint8;
    if header.float { sample = .float32; } else if header.bits > 8 { sample = .uint16; }
    let layout = PixelLayout(channels: channels, sample: sample);
    .Ok(ImageInfo(width: header.width, height: header.height, planes: [PlaneInfo(width: header.width, height: header.height, layout: layout)], color: header.color, alpha: alpha, orientation: Orientation(exifValue: header.orientation), frame: .None, metadata: parts.metadata))
}

/// A bare codestream is its own codestream; a container's comes from its
/// jxlc box or its jxlp boxes joined (each starts with a 4-byte index).
func splitContainer(data: Array[UInt8]) -> Result[Parts, ImageError] {
    var parts = Parts(codestream: [], metadata: ImageMetadata());
    if data.count >= 2 and data(0) == 0xff and data(1) == 0x0a {
        parts.codestream = data;
        return .Ok(parts);
    }
    var at: Int64 = 0;
    while at + 8 <= data.count {
        var size = uint32At(data, at);
        let kind = uint32At(data, at + 4);
        var header: Int64 = 8;
        if size == 1 {
            if at + 16 > data.count or uint32At(data, at + 8) != 0 { return .Err(jxlError("box size ends early or is over 4 GB")); }
            size = uint32At(data, at + 12);
            header = 16;
        } else if size == 0 {
            size = data.count - at;
        }
        if size < header or at + size > data.count {
            // A codestream box may be cut short; the headers may still be there.
            if kind != code("jxlc") and kind != code("jxlp") { return .Err(ImageError(kind: .truncated, format: "jxl", message: "box runs past the end of the file")); }
            size = data.count - at;
        }
        let start = at + header;
        let end = at + size;
        if kind == code("jxlc") {
            parts.codestream.append(contentsOf: slice(data, start, end));
        } else if kind == code("jxlp") and end - start >= 4 {
            parts.codestream.append(contentsOf: slice(data, start + 4, end));
        } else if kind == code("Exif") and end - start >= 4 {
            // A 4-byte offset to the TIFF header, then the EXIF. Some
            // writers (pillow-jxl-plugin) leave the offset out.
            let first = uint32At(data, start);
            if first == 0x4d4d002a or first == 0x49492a00 {
                parts.metadata.exif = .Some(slice(data, start, end));
            } else if start + 4 + first <= end {
                parts.metadata.exif = .Some(slice(data, start + 4 + first, end));
            }
        } else if kind == code("xml ") {
            parts.metadata.xmp = .Some(String(fromUtf8Lossy: data(start..<end)));
        }
        at = end;
    }
    if parts.codestream.isEmpty { return .Err(jxlError("container has no codestream box")); }
    .Ok(parts)
}

/// Bits from least to most significant within each byte, as JPEG XL packs
/// its headers.
struct BitReader {
    let data: Array[UInt8];
    var position: Int64;

    mutating func read(count: Int64) -> Result[Int64, ImageError] {
        if self.position + count > self.data.count * 8 { return .Err(jxlTruncated()); }
        var v: Int64 = 0;
        for i in 0..<count {
            let p = self.position + i;
            v = v | (((byteAt(self.data, p >> 3) >> (p & 7)) & 1) << i);
        }
        self.position += count;
        .Ok(v)
    }

    mutating func flag() -> Result[Bool, ImageError] { .Ok((try self.read(1)) == 1) }

    /// U32: a 2-bit selector picks one of four (bits, offset) pairs; zero
    /// bits means the offset alone.
    mutating func u32(choices: Array[Int64]) -> Result[Int64, ImageError] {
        let selector = try self.read(2);
        let bits = choices(selector * 2);
        let offset = choices(selector * 2 + 1);
        .Ok((try self.read(bits)) + offset)
    }

    mutating func enumValue() -> Result[Int64, ImageError] { self.u32([0, 0, 0, 1, 4, 2, 6, 18]) }
}

/// What the headers say.
struct Header {
    var width: Int64;
    var height: Int64;
    var orientation: Int64;
    var bits: Int64;
    var float: Bool;
    var gray: Bool;
    /// -1 without an alpha channel, 0 straight, 1 premultiplied.
    var alpha: Int64;
    var color: ColorInfo;
}

func readHeaders(mutating bits: BitReader) -> Result[Header, ImageError] {
    let size = try readSize(bits);
    var header = Header(width: size.0, height: size.1, orientation: 1, bits: 8, float: false, gray: false, alpha: -1, color: ColorInfo.srgb);
    // ImageMetadata; all_default means 8-bit sRGB, no extra channels.
    if try bits.flag() { return .Ok(header); }
    if try bits.flag() {
        header.orientation = (try bits.read(3)) + 1;
        if try bits.flag() { let _ = try readSize(bits); }
        if try bits.flag() { try skipPreview(bits); }
        if try bits.flag() { try skipAnimation(bits); }
    }
    let depth = try readBitDepth(bits);
    header.bits = depth.0;
    header.float = depth.1;
    let _ = try bits.flag();
    let extra = try bits.u32([0, 0, 0, 1, 4, 2, 12, 1]);
    for _ in 0..<extra {
        let kind = try readExtraChannel(bits);
        if kind >= 0 and header.alpha < 0 { header.alpha = kind; }
    }
    let _ = try bits.flag();
    try readColorEncoding(bits, header);
    .Ok(header)
}

/// SizeHeader: small sizes in multiples of 8, else U32s; a ratio code
/// derives the width from the height.
func readSize(mutating bits: BitReader) -> Result[(Int64, Int64), ImageError] {
    let small = try bits.flag();
    var height: Int64 = 0;
    if small { height = ((try bits.read(5)) + 1) * 8; } else { height = try bits.u32([9, 1, 13, 1, 18, 1, 30, 1]); }
    let ratio = try bits.read(3);
    var width: Int64 = 0;
    if ratio != 0 {
        let numerators: [Int64] = [1, 12, 4, 3, 16, 5, 2];
        let denominators: [Int64] = [1, 10, 3, 2, 9, 4, 1];
        width = height * numerators(ratio - 1) / denominators(ratio - 1);
    } else if small {
        width = ((try bits.read(5)) + 1) * 8;
    } else {
        width = try bits.u32([9, 1, 13, 1, 18, 1, 30, 1]);
    }
    .Ok((width, height))
}

func skipPreview(mutating bits: BitReader) -> Result[(), ImageError] {
    let div8 = try bits.flag();
    let eighths: [Int64] = [0, 16, 0, 32, 5, 1, 9, 33];
    let plain: [Int64] = [6, 1, 8, 65, 10, 321, 12, 1345];
    if div8 { let _ = try bits.u32(eighths); } else { let _ = try bits.u32(plain); }
    let ratio = try bits.read(3);
    if ratio == 0 {
        if div8 { let _ = try bits.u32(eighths); } else { let _ = try bits.u32(plain); }
    }
    .Ok(())
}

func skipAnimation(mutating bits: BitReader) -> Result[(), ImageError] {
    let _ = try bits.u32([0, 100, 0, 1000, 10, 1, 30, 1]);
    let _ = try bits.u32([0, 1, 0, 1001, 8, 1, 10, 1]);
    let _ = try bits.u32([0, 0, 3, 0, 16, 0, 32, 0]);
    let _ = try bits.flag();
    .Ok(())
}

/// (bits per sample, floating point).
func readBitDepth(mutating bits: BitReader) -> Result[(Int64, Bool), ImageError] {
    if try bits.flag() {
        let sampleBits = try bits.u32([0, 32, 0, 16, 0, 24, 6, 1]);
        let _ = try bits.read(4);
        return .Ok((sampleBits, true));
    }
    .Ok((try bits.u32([0, 8, 0, 10, 0, 12, 6, 1]), false))
}

/// An ExtraChannelInfo: 0 or 1 for straight or premultiplied alpha, -1
/// for any other kind of channel.
func readExtraChannel(mutating bits: BitReader) -> Result[Int64, ImageError] {
    // all_default is an 8-bit straight alpha channel.
    if try bits.flag() { return .Ok(0); }
    let kind = try bits.enumValue();
    let _ = try readBitDepth(bits);
    let _ = try bits.u32([0, 0, 0, 3, 0, 4, 3, 1]);
    let nameLength = try bits.u32([0, 0, 4, 0, 5, 16, 10, 48]);
    for _ in 0..<nameLength { let _ = try bits.read(8); }
    if kind == 0 {
        if try bits.flag() { return .Ok(1); }
        return .Ok(0);
    }
    // Spot colours carry four half floats; colour filter arrays a channel.
    if kind == 2 {
        for _ in 0..<4 { let _ = try bits.read(16); }
    }
    if kind == 5 { let _ = try bits.u32([0, 1, 2, 0, 4, 3, 8, 19]); }
    .Ok(-1)
}

func skipCustomXy(mutating bits: BitReader) -> Result[(), ImageError] {
    let choices: [Int64] = [19, 0, 19, 524288, 20, 1048576, 21, 2097152];
    let _ = try bits.u32(choices);
    let _ = try bits.u32(choices);
    .Ok(())
}

/// ColorEncoding into CICP-style `ColorInfo`. With an ICC profile (coded
/// later in the stream, not read here) only gray-or-colour is known.
func readColorEncoding(mutating bits: BitReader, mutating header: Header) -> Result[(), ImageError] {
    if try bits.flag() { return .Ok(()); }
    let wantIcc = try bits.flag();
    let space = try bits.enumValue();
    header.gray = space == 1;
    if wantIcc { return .Ok(()); }
    var white: Int64 = 1;
    if space != 2 {
        white = try bits.enumValue();
        if white == 2 { try skipCustomXy(bits); }
    }
    var primaries: Int64 = 1;
    if space != 1 and space != 2 {
        primaries = try bits.enumValue();
        if primaries == 2 {
            for _ in 0..<3 { try skipCustomXy(bits); }
        }
    }
    var transfer: Int64 = 13;
    if space == 2 {
        // XYB decodes to linear sRGB unless told otherwise.
        transfer = 8;
    } else if try bits.flag() {
        let gamma = try bits.read(24);
        transfer = 2;
        if gamma == 4545455 { transfer = 4; }
        if gamma == 3571429 { transfer = 5; }
        if gamma == 10000000 { transfer = 8; }
    } else {
        transfer = try bits.enumValue();
    }
    let _ = try bits.enumValue();
    var cicp = primaries;
    // CICP has Display P3 (D65 white, 12) apart from DCI-P3 (11).
    if primaries == 11 and white == 1 { cicp = 12; }
    if white == 2 or white == 10 { cicp = 2; }
    header.color = ColorInfo(primaries: cicp, transfer: transfer, matrix: 0, fullRange: true);
    .Ok(())
}
