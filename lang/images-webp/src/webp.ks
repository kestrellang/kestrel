module images.webp

import images.(Animation, ImageFormat, ImageDecoder, ImageSink, DecodeOptions, EncodeOptions, DecodeStatus, ImageError, ImageInfo, ImageMetadata, PixelLayout, ColorInfo, AlphaMode, Orientation, RawImage, Rect, PlaneInfo, SinkChoice, FrameInfo, FrameDispose, FrameBlend, exifOrientation)

// The RIFF container: simple files (one VP8L chunk) and extended ones
// (VP8X with ICC, EXIF, XMP and ANIM/ANMF animation frames).

/// The WebP format: decodes lossy and lossless stills and animations, and
/// encodes them losslessly.
///
/// # Examples
///
/// ```
/// var formats = Formats.standard;
/// formats.add(WebpFormat());
/// let image = try Image[Rgba8].load(path: "logo.webp", formats: formats);
/// ```
public struct WebpFormat: ImageFormat {
    public init() {}

    public var name: String { "webp" }
    public var extensions: Array[String] { ["webp"] }

    public func matches(header: Array[UInt8]) -> Bool {
        header.count >= 12 and fourCC(header, 0) == "RIFF" and fourCC(header, 8) == "WEBP"
    }

    public func makeDecoder(options: DecodeOptions) -> any ImageDecoder { WebpDecoder(options: options) }

    public func canEncode(layout: PixelLayout) -> Bool { layout == .rgba8 }

    public func preferredLayout(for layout: PixelLayout) -> PixelLayout { .rgba8 }

    public func encode(image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        encodeWebpStill(image, options)
    }

    public func encode(animation animation: Animation, options options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
        encodeWebpAnimation(animation.frames, animation.width, animation.height, animation.loopCount, options)
    }
}

func webpError(message: String) -> ImageError { ImageError(kind: .corrupt, format: "webp", message: message) }

func fourCC(data: Array[UInt8], at: Int64) -> String {
    var bytes: [UInt8] = [];
    for i in 0..<4 { bytes.append(data(at + i)); }
    String(fromUtf8Lossy: bytes)
}

func uint24(data: Array[UInt8], at: Int64) -> Int64 {
    Int64(from: data(at)) | (Int64(from: data(at + 1)) << 8) | (Int64(from: data(at + 2)) << 16)
}

func uint32(data: Array[UInt8], at: Int64) -> Int64 {
    uint24(data, at) | (Int64(from: data(at + 3)) << 24)
}

struct WebpDecoder: ImageDecoder {
    let options: DecodeOptions;
    var data: Array[UInt8];
    var position: Int64;
    /// Where the RIFF payload ends; 0 before the header is read.
    var end: Int64;
    var done: Bool;
    var extended: Bool;
    var hasAlpha: Bool;
    var animated: Bool;
    var canvasWidth: Int64;
    var canvasHeight: Int64;
    var loopCount: Int64;
    var frames: Int64;
    var metadata: ImageMetadata;
    var orientation: Orientation;
    /// A still image waits for metadata chunks after it before ending.
    var stillPending: Bool;
    /// The still image's ALPH chunk (start, size), seen before its VP8 chunk.
    var alphaChunk: (Int64, Int64)?;

    init(options options: DecodeOptions) {
        self.options = options;
        self.data = [];
        self.position = 0;
        self.end = 0;
        self.done = false;
        self.extended = false;
        self.hasAlpha = false;
        self.animated = false;
        self.canvasWidth = 0;
        self.canvasHeight = 0;
        self.loopCount = 0;
        self.frames = 0;
        self.metadata = ImageMetadata();
        self.orientation = .normal;
        self.stillPending = false;
        self.alphaChunk = .None;
    }

    mutating func write(input: Array[UInt8], mutating into sink: any ImageSink) -> Result[DecodeStatus, ImageError] {
        if self.done { return .Ok(.done); }
        self.data.append(contentsOf: input);
        if self.end == 0 {
            if self.data.count < 12 { return .Ok(.needsInput); }
            if not WebpFormat().matches(self.data) { return .Err(webpError("missing RIFF/WEBP header")); }
            self.end = 8 + uint32(self.data, 4);
            self.position = 12;
        }
        // Chunks: a four-character code, a size and an even-padded payload.
        while self.position + 8 <= self.end {
            if self.data.count < self.position + 8 { return .Ok(.needsInput); }
            let kind = fourCC(self.data, self.position);
            let size = uint32(self.data, self.position + 4);
            let start = self.position + 8;
            if start + size > self.end { return .Err(webpError("chunk runs past the end of the file")); }
            if self.data.count < start + size { return .Ok(.needsInput); }
            try self.chunk(kind, start, size, into: sink);
            self.position = start + size + (size & 1);
        }
        if self.data.count < self.end { return .Ok(.needsInput); }
        try self.finishFile(into: sink);
        .Ok(.done)
    }

    mutating func finish(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if not self.done { return .Err(ImageError(kind: .truncated, format: "webp", message: "data ended early")); }
        .Ok(())
    }

    mutating func finishFile(mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if self.frames == 0 { return .Err(webpError("the file holds no image")); }
        if self.stillPending { sink.endImage(0, self.metadata); }
        self.done = true;
        .Ok(())
    }

    mutating func chunk(kind: String, start: Int64, size: Int64, mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if kind == "VP8X" {
            if size < 10 { return .Err(webpError("short VP8X chunk")); }
            let flags = Int64(from: self.data(start));
            self.extended = true;
            self.hasAlpha = (flags & 0x10) != 0;
            self.animated = (flags & 0x02) != 0;
            self.canvasWidth = uint24(self.data, start + 4) + 1;
            self.canvasHeight = uint24(self.data, start + 7) + 1;
            return .Ok(());
        }
        if kind == "VP8L" {
            if self.animated or self.frames > 0 { return .Ok(()); }
            let image = try self.decodeBitstream(kind, start, size);
            self.deliver(image, .None, into: sink);
            self.stillPending = true;
            return .Ok(());
        }
        if kind == "ALPH" {
            if not self.animated { self.alphaChunk = .Some((start, size)); }
            return .Ok(());
        }
        if kind == "VP8 " {
            if self.animated or self.frames > 0 { return .Ok(()); }
            let image = try self.decodeLossyChunk(start, size, self.alphaChunk);
            self.deliver(image, .None, into: sink);
            self.stillPending = true;
            return .Ok(());
        }
        if kind == "ANIM" {
            if size < 6 { return .Err(webpError("short ANIM chunk")); }
            self.loopCount = Int64(from: self.data(start + 4)) | (Int64(from: self.data(start + 5)) << 8);
            return .Ok(());
        }
        if kind == "ANMF" { return self.readFrame(start, size, into: sink); }
        if kind == "ICCP" {
            self.metadata.iccProfile = .Some(self.slice(start, size));
            return .Ok(());
        }
        if kind == "EXIF" {
            let exif = self.slice(start, size);
            self.orientation = exifOrientation(exif);
            if self.options.keepMetadata { self.metadata.exif = .Some(exif); }
            return .Ok(());
        }
        if kind == "XMP " {
            if self.options.keepMetadata { self.metadata.xmp = .Some(String(fromUtf8Lossy: self.slice(start, size))); }
            return .Ok(());
        }
        if self.options.keepMetadata { self.metadata.unknownChunks.append((kind, self.slice(start, size))); }
        .Ok(())
    }

    func slice(start: Int64, size: Int64) -> Array[UInt8] {
        var out: [UInt8] = [];
        out.reserveCapacity(size);
        for i in start..<(start + size) { out.append(self.data(i)); }
        out
    }

    /// One ANMF frame: placement, timing, then its image chunks.
    mutating func readFrame(start: Int64, size: Int64, mutating into sink: any ImageSink) -> Result[(), ImageError] {
        if size < 16 { return .Err(webpError("short ANMF chunk")); }
        let x = uint24(self.data, start) * 2;
        let y = uint24(self.data, start + 3) * 2;
        let duration = uint24(self.data, start + 12);
        let flags = Int64(from: self.data(start + 15));
        var dispose = FrameDispose.none;
        if (flags & 1) != 0 { dispose = .background; }
        var blend = FrameBlend.over;
        if (flags & 2) != 0 { blend = .source; }
        // The frame's own chunks follow its 16-byte header.
        var at = start + 16;
        var alpha: (Int64, Int64)? = .None;
        while at + 8 <= start + size {
            let kind = fourCC(self.data, at);
            let length = uint32(self.data, at + 4);
            if at + 8 + length > start + size { return .Err(webpError("frame chunk runs past its frame")); }
            if kind == "ALPH" { alpha = .Some((at + 8, length)); }
            if kind == "VP8L" or kind == "VP8 " {
                var image = RawImage(width: 1, height: 1, layout: .rgba8);
                if kind == "VP8L" {
                    image = try self.decodeBitstream(kind, at + 8, length);
                } else {
                    image = try self.decodeLossyChunk(at + 8, length, alpha);
                }
                let info = FrameInfo(durationMilliseconds: duration, region: Rect(x: x, y: y, width: image.width, height: image.height), dispose: dispose, blend: blend, canvasWidth: self.canvasWidth, canvasHeight: self.canvasHeight, loopCount: self.loopCount);
                self.deliver(image, .Some(info), into: sink);
                sink.endImage(self.frames - 1, self.metadata);
                return .Ok(());
            }
            at = at + 8 + length + (length & 1);
        }
        .Err(webpError("a frame has no image data"))
    }

    /// Decodes a VP8L chunk to a RawImage.
    func decodeBitstream(kind: String, start: Int64, size: Int64) -> Result[RawImage, ImageError] {
        if size < 5 or self.data(start) != 0x2F { return .Err(webpError("missing VP8L signature")); }
        let header = uint32(self.data, start + 1);
        let width = (header & 0x3FFF) + 1;
        let height = ((header >> 14) & 0x3FFF) + 1;
        let alphaUsed = ((header >> 28) & 1) != 0;
        if (header >> 29) != 0 { return .Err(webpError("unknown VP8L version")); }
        try self.options.check("webp", width, height);
        let pixels = match decodeLossless(self.data, start + 5, start + size, width, height) {
            .Ok(p) => p,
            .Err(message) => { return .Err(webpError(message)); }
        };
        var layout = PixelLayout.rgb8;
        if alphaUsed or self.hasAlpha or self.animated { layout = .rgba8; }
        let channels = layout.channels.count;
        var raw = RawImage(width: width, height: height, layout: layout);
        var bytes = raw.planes(0).bytes;
        raw.planes(0).bytes = [];
        for i in 0..<(width * height) {
            let p = Int64(from: pixels(i));
            bytes(i * channels) = UInt8(truncating: p >> 16);
            bytes(i * channels + 1) = UInt8(truncating: p >> 8);
            bytes(i * channels + 2) = UInt8(truncating: p);
            if channels == 4 { bytes(i * channels + 3) = UInt8(truncating: p >> 24); }
        }
        raw.planes(0).bytes = bytes;
        .Ok(raw)
    }

    /// Decodes a "VP8 " chunk, with its ALPH chunk if it has one.
    func decodeLossyChunk(start: Int64, size: Int64, alphaChunk: (Int64, Int64)?) -> Result[RawImage, ImageError] {
        if size < 10 { return .Err(webpError("short VP8 chunk")); }
        let width = (Int64(from: self.data(start + 6)) | (Int64(from: self.data(start + 7)) << 8)) & 0x3FFF;
        let height = (Int64(from: self.data(start + 8)) | (Int64(from: self.data(start + 9)) << 8)) & 0x3FFF;
        try self.options.check("webp", width, height);
        let frame = match decodeLossy(self.data, start, size) {
            .Ok(f) => f,
            .Err(message) => { return .Err(webpError(message)); }
        };
        var alpha: Array[UInt8]? = .None;
        if let .Some((alphaStart, alphaSize)) = alphaChunk {
            alpha = match decodeAlpha(self.data, alphaStart, alphaSize, width, height) {
                .Ok(a) => .Some(a),
                .Err(message) => { return .Err(webpError(message)); }
            };
        } else if self.hasAlpha or self.animated {
            alpha = .Some(Array[UInt8](repeating: 255, count: width * height));
        }
        var layout = PixelLayout.rgb8;
        if let .Some(_) = alpha { layout = .rgba8; }
        var raw = RawImage(width: width, height: height, layout: layout);
        raw.planes(0).bytes = frameToRgb(frame, alpha);
        .Ok(raw)
    }

    /// Sends a decoded image (without ending it) as the next image.
    mutating func deliver(image: RawImage, frame: FrameInfo?, mutating into sink: any ImageSink) {
        let index = self.frames;
        self.frames = self.frames + 1;
        let plane = image.planes(0);
        let info = ImageInfo(width: image.width, height: image.height, planes: [PlaneInfo(width: image.width, height: image.height, layout: plane.layout)], color: .srgb, alpha: image.alpha, orientation: self.orientation, frame: frame, metadata: self.metadata);
        if sink.beginImage(index, info) != .decode { return; }
        sink.receive(0, Rect(x: 0, y: 0, width: image.width, height: image.height), plane.bytes, plane.strideBytes);
    }
}
