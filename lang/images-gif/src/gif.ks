module images.gif

import images.(Animation, Image, Rgba8, IndexedImage, ConversionOptions, ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, ImageInfo, ImageMetadata, PixelLayout, ColorInfo, AlphaMode, Orientation, RawImage, Rect, PlaneInfo, SinkChoice, FrameInfo, FrameDispose, FrameBlend)

// GIF87a and GIF89a: palette images with LZW compression, optionally
// animated. Each frame goes to the sink as its own image with
// `FrameInfo`; `Animation` and `FrameCompositor` put frames on the canvas.

/// The GIF format: decodes stills and animations, and encodes them.
/// Encoding keeps images with few enough colors exact and quantizes the
/// rest to `maxColors` (see `IndexedImage`).
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(GifFormat());
/// let animation = try Animation.load(path: "spinner.gif", formats: formats);
/// let frames = try animation.composited[Rgba8]();
/// let gif = try GifFormat(dither: true).encode(animation: animation, options: EncodeOptions());
/// ```
public struct GifFormat: ImageFormat {
    /// Palette entries per frame when encoding, 2 to 256.
    public var maxColors: Int64;
    /// Floyd–Steinberg dithering when a frame has to be quantized.
    public var dither: Bool;

    public init(maxColors maxColors: Int64 = 256, dither dither: Bool = false) {
        self.maxColors = maxColors;
        self.dither = dither;
    }

    public var name: String { "gif" }
    public var extensions: Array[String] { ["gif"] }

    public func matches(header: Array[UInt8]) -> Bool {
        header.count >= 6 and header(0) == 71 and header(1) == 73 and header(2) == 70 and header(3) == 56 and (header(4) == 55 or header(4) == 57) and header(5) == 97
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { GifDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool { layout == .rgba8 }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout { .rgba8 }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        // A local, not `[image]`: an array literal takes a borrowed
        // parameter without cloning it today (see the compiler test
        // borrowed_param_in_array_literal_clones.ks).
        let still = image;
        encodeGif([still], image.width, image.height, 1, false, self, options)
    }

    public func encode(animation animation: Animation, options options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        encodeGif(animation.frames, animation.width, animation.height, animation.loopCount, true, self, options)
    }
}

func gifError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "gif", message: message) }

/// What the decoder expects next.
let stageHeader: Int64 = 0;
let stageBlocks: Int64 = 1;
let stageDone: Int64 = 2;

struct GifDecoder: ImageDecoder {
    let options: DecodeOptions;
    var data: Array[UInt8];
    var position: Int64;
    var stage: Int64;
    var width: Int64;
    var height: Int64;
    /// RGB triples; empty without a global color table.
    var globalPalette: Array[UInt8];
    var loopCount: Int64;
    /// The pending graphic control extension, applied to the next image.
    var delay: Int64;
    var dispose: FrameDispose;
    var transparent: Int64;
    var frames: Int64;
    var metadata: ImageMetadata;

    init(options options: DecodeOptions) {
        self.options = options;
        self.data = [];
        self.position = 0;
        self.stage = stageHeader;
        self.width = 0;
        self.height = 0;
        self.globalPalette = [];
        self.loopCount = 1;
        self.delay = 0;
        self.dispose = .none;
        self.transparent = -1;
        self.frames = 0;
        self.metadata = ImageMetadata();
    }

    mutating func write(input: Array[UInt8], mutating into sink: any ImageSink) -> Result[DecodeStatus, ImageError] {
        if self.stage == stageDone { return .Ok(.done); }
        self.compact();
        self.data.append(contentsOf: input);
        loop {
            if self.stage == stageHeader {
                let progressed = try self.readHeader();
                if not progressed { return .Ok(.needsInput); }
                continue;
            }
            if self.available < 1 { return .Ok(.needsInput); }
            let introducer = self.data(self.position);
            if introducer == 0x3B {
                self.stage = stageDone;
                return .Ok(.done);
            }
            if introducer == 0x21 {
                let progressed = try self.readExtension();
                if not progressed { return .Ok(.needsInput); }
                continue;
            }
            if introducer == 0x2C {
                let progressed = try self.readImage(into: sink);
                if not progressed { return .Ok(.needsInput); }
                continue;
            }
            return .Err(gifError("unknown block type \(introducer)"));
        }
    }

    /// Files that stop between blocks without a trailer are common and
    /// accepted once they hold a frame; a frame cut short is an error.
    mutating func finish(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if self.stage == stageDone { return .Ok(()); }
        if self.stage == stageBlocks and self.frames > 0 and self.available == 0 { return .Ok(()); }
        .Err(ImageError(kind: .truncated, format: "gif", message: "data ended in the middle of a block"))
    }

    var available: Int64 { self.data.count - self.position }

    func byte(offset: Int64) -> Int64 { Int64(from: self.data(self.position + offset)) }

    func uint16(offset: Int64) -> Int64 { self.byte(offset) | (self.byte(offset + 1) << 8) }

    mutating func compact() {
        if self.position < 4096 or self.position * 2 < self.data.count { return; }
        var rest: [UInt8] = [];
        for i in self.position..<self.data.count { rest.append(self.data(i)); }
        self.data = rest;
        self.position = 0;
    }

    /// The bytes `count` from `offset` on.
    func bytes(offset: Int64, count: Int64) -> Array[UInt8] {
        var out: [UInt8] = [];
        out.reserveCapacity(count);
        for i in 0..<count { out.append(self.data(self.position + offset + i)); }
        out
    }

    /// The length of the sub-block chain starting at `offset`, including
    /// its zero terminator, or -1 if it hasn't all arrived.
    func subBlocksLength(offset: Int64) -> Int64 {
        var at = offset;
        loop {
            if at >= self.available { return -1; }
            let size = self.byte(at);
            at = at + 1 + size;
            if size == 0 { return at - offset; }
        }
    }

    /// The payload of the sub-block chain at `offset`, joined.
    func subBlocks(offset: Int64) -> Array[UInt8] {
        var out: [UInt8] = [];
        var at = offset;
        loop {
            let size = self.byte(at);
            if size == 0 { return out; }
            for i in 0..<size { out.append(self.data(self.position + at + 1 + i)); }
            at = at + 1 + size;
        }
    }

    /// Header, logical screen descriptor and global color table.
    mutating func readHeader() -> Result[Bool, ImageError] {
        if self.available < 13 { return .Ok(false); }
        if not GifFormat().matches(self.bytes(0, 6)) { return .Err(gifError("missing GIF signature")); }
        let flags = self.byte(10);
        var tableBytes: Int64 = 0;
        if (flags & 0x80) != 0 { tableBytes = 3 * (2 << (flags & 7)); }
        if self.available < 13 + tableBytes { return .Ok(false); }
        self.width = self.uint16(6);
        self.height = self.uint16(8);
        self.globalPalette = self.bytes(13, tableBytes);
        self.position = self.position + 13 + tableBytes;
        self.stage = stageBlocks;
        .Ok(true)
    }

    mutating func readExtension() -> Result[Bool, ImageError] {
        if self.available < 2 { return .Ok(false); }
        let label = self.byte(1);
        let length = self.subBlocksLength(2);
        if length < 0 { return .Ok(false); }
        let body = self.subBlocks(2);
        self.position = self.position + 2 + length;
        if label == 0xF9 and body.count >= 4 {
            // Graphic control: disposal, delay and transparency.
            let flags = Int64(from: body(0));
            let method = (flags >> 2) & 7;
            self.dispose = .none;
            if method == 2 { self.dispose = .background; }
            if method == 3 { self.dispose = .previous; }
            self.delay = (Int64(from: body(1)) | (Int64(from: body(2)) << 8)) * 10;
            self.transparent = -1;
            if (flags & 1) != 0 { self.transparent = Int64(from: body(3)); }
            return .Ok(true);
        }
        if label == 0xFF and body.count >= 14 {
            // NETSCAPE2.0 (or ANIMEXTS1.0) sub-block 1 holds the loop count.
            var name: [UInt8] = [];
            for i in 0..<11 { name.append(body(i)); }
            let id = String(fromUtf8Lossy: name);
            if (id == "NETSCAPE2.0" or id == "ANIMEXTS1.0") and body(11) == 1 {
                // The stored count is repeats after the first play
                // (browsers' reading); 0 still means forever.
                let repeats = Int64(from: body(12)) | (Int64(from: body(13)) << 8);
                self.loopCount = 0;
                if repeats > 0 { self.loopCount = repeats + 1; }
            } else if self.options.keepMetadata and id == "XMP DataXMP" {
                self.metadata.xmp = .Some(String(fromUtf8Lossy: self.xmpPayload(body)));
            }
            return .Ok(true);
        }
        if label == 0xFE and self.options.keepMetadata {
            self.metadata.text.append(("comment", String(fromUtf8Lossy: body)));
        }
        .Ok(true)
    }

    /// XMP's sub-blocks hold the packet verbatim (the length bytes are
    /// part of it), followed by a 257-byte "magic trailer".
    func xmpPayload(body: Array[UInt8]) -> Array[UInt8] {
        var out: [UInt8] = [];
        var end = body.count - 257;
        if end < 11 { end = 11; }
        for i in 11..<end { out.append(body(i)); }
        out
    }

    /// One image: descriptor, color table and LZW data.
    mutating func readImage(mutating into sink: any ImageSink) -> Result[Bool, ImageError] {
        if self.available < 10 { return .Ok(false); }
        let flags = self.byte(9);
        var tableBytes: Int64 = 0;
        if (flags & 0x80) != 0 { tableBytes = 3 * (2 << (flags & 7)); }
        if self.available < 11 + tableBytes { return .Ok(false); }
        let length = self.subBlocksLength(11 + tableBytes);
        if length < 0 { return .Ok(false); }
        let left = self.uint16(1);
        let top = self.uint16(3);
        let width = self.uint16(5);
        let height = self.uint16(7);
        var palette = self.globalPalette;
        if tableBytes > 0 { palette = self.bytes(10, tableBytes); }
        let codeSize = self.byte(10 + tableBytes);
        let compressed = self.subBlocks(11 + tableBytes);
        self.position = self.position + 11 + tableBytes + length;
        try self.options.check("gif", width, height);
        if self.frames == 0 and (self.width == 0 or self.height == 0) {
            // Some writers leave the screen size zero; use the frame's.
            self.width = left + width;
            self.height = top + height;
        }
        let frame = FrameInfo(durationMilliseconds: self.delay, region: Rect(x: left, y: top, width: width, height: height), dispose: self.dispose, blend: .over, canvasWidth: self.width, canvasHeight: self.height, loopCount: self.loopCount);
        let info = ImageInfo(width: width, height: height, planes: [PlaneInfo(width: width, height: height, layout: .rgba8)], color: .srgb, alpha: .straight, orientation: .normal, frame: .Some(frame), metadata: self.metadata);
        let index = self.frames;
        self.frames = self.frames + 1;
        let transparent = self.transparent;
        // The control extension covers only the image right after it.
        self.delay = 0;
        self.dispose = .none;
        self.transparent = -1;
        if sink.beginImage(index, info) != .decode {
            sink.endImage(index, self.metadata);
            return .Ok(true);
        }
        var indices: [UInt8] = [];
        let message = decompressLzw(compressed, codeSize, width * height, indices);
        if not message.isEmpty { return .Err(gifError(message)); }
        // Short data leaves the rest of the frame at index 0, as browsers do.
        while indices.count < width * height { indices.append(0); }
        let interlaced = (flags & 0x40) != 0;
        deliverRows(indices, palette, transparent, width, height, interlaced, sink);
        sink.endImage(index, self.metadata);
        .Ok(true)
    }
}

/// Expands palette indices to RGBA rows and sends them in display order.
/// Interlaced frames store rows 0, 8, 16…, then 4, 12…, then 2, 6…, then
/// the odd rows.
func deliverRows(indices: Array[UInt8], palette: Array[UInt8], transparent: Int64, width: Int64, height: Int64, interlaced: Bool, mutating sink: any ImageSink) {
    var row = Array[UInt8](repeating: 0, count: width * 4);
    let colors = palette.count / 3;
    for y in 0..<height {
        let stored = storedRow(y, height, interlaced);
        for x in 0..<width {
            let i = Int64(from: indices(stored * width + x));
            let at = x * 4;
            if i == transparent {
                row(at) = 0;
                row(at + 1) = 0;
                row(at + 2) = 0;
                row(at + 3) = 0;
                continue;
            }
            // Indices past the palette are black, as in Pillow.
            if i < colors {
                row(at) = palette(i * 3);
                row(at + 1) = palette(i * 3 + 1);
                row(at + 2) = palette(i * 3 + 2);
            } else {
                row(at) = 0;
                row(at + 1) = 0;
                row(at + 2) = 0;
            }
            row(at + 3) = 255;
        }
        sink.receive(0, Rect(x: 0, y: y, width: width, height: 1), row, width * 4);
    }
}

/// Which stored row holds display row `y`.
func storedRow(y: Int64, height: Int64, interlaced: Bool) -> Int64 {
    if not interlaced { return y; }
    // Rows in passes 1-3 come before the pass holding `y`.
    let pass1 = (height + 7) / 8;
    let pass2 = (height + 3) / 8;
    let pass3 = (height + 1) / 4;
    if y % 8 == 0 { return y / 8; }
    if y % 8 == 4 { return pass1 + y / 8; }
    if y % 4 == 2 { return pass1 + pass2 + y / 4; }
    pass1 + pass2 + pass3 + y / 2
}
