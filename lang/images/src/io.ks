module images

import std.files.(Path, File)

// The one-call helpers: decode or load a whole file, encode or save an
// image. Everything here is built on `ImageFormat` and `CollectingSink`.

extend RawImage {
    /// Decodes the first image in `data`, exactly as stored (orientation
    /// recorded, not applied).
    ///
    /// # Examples
    ///
    /// ```
    /// let raw = try RawImage.decode(data: bytes);
    /// print(raw.layout.description);
    /// ```
    public static func decode(data data: Array[UInt8], options options: DecodeOptions = DecodeOptions(), formats formats: Formats = Formats.standard) -> Result[RawImage, ImageError] {
        let images = try decodeImages(data, options, formats, true);
        .Ok(images(0).placedOnCanvas())
    }

    /// An animation frame that covers only part of its canvas, drawn on a
    /// zeroed (transparent) canvas; anything else unchanged. This is what
    /// `decode` returns for the first frame of an animation.
    public func placedOnCanvas() -> RawImage {
        guard let .Some(info) = self.frame else { return self; }
        let region = info.region;
        if not self.isInterleaved or (region.x == 0 and region.y == 0 and self.width == info.canvasWidth and self.height == info.canvasHeight) {
            return self;
        }
        var canvas = RawImage(width: info.canvasWidth, height: info.canvasHeight, layout: self.layout);
        canvas.color = self.color;
        canvas.alpha = self.alpha;
        canvas.orientation = self.orientation;
        canvas.metadata = self.metadata;
        canvas.frame = .Some(FrameInfo(durationMilliseconds: info.durationMilliseconds, region: Rect(x: 0, y: 0, width: info.canvasWidth, height: info.canvasHeight), dispose: info.dispose, blend: info.blend, canvasWidth: info.canvasWidth, canvasHeight: info.canvasHeight, loopCount: info.loopCount));
        let area = clampRect(Rect(x: region.x, y: region.y, width: self.width, height: self.height), info.canvasWidth, info.canvasHeight);
        let bpp = self.layout.bytesPerPixel;
        let source = self.planes(0);
        var bytes = canvas.planes(0).bytes;
        canvas.planes(0).bytes = [];
        for y in area.y..<(area.y + area.height) {
            copyBytes(from: source.bytes, offset: (y - region.y) * source.strideBytes + (area.x - region.x) * bpp, into: bytes, at: (y * info.canvasWidth + area.x) * bpp, count: area.width * bpp);
        }
        canvas.planes(0).bytes = bytes;
        canvas
    }

    /// Decodes every image in `data`: pages, sizes or frames.
    public static func decodeAll(data data: Array[UInt8], options options: DecodeOptions = DecodeOptions(), formats formats: Formats = Formats.standard) -> Result[Array[RawImage], ImageError] {
        decodeImages(data, options, formats, false)
    }

    public static func load(path path: String, options options: DecodeOptions = DecodeOptions(), formats formats: Formats = Formats.standard) -> Result[RawImage, ImageError] {
        let data = try readImageFile(path);
        RawImage.decode(data: data, options: options, formats: formats)
    }

    public static func loadAll(path path: String, options options: DecodeOptions = DecodeOptions(), formats formats: Formats = Formats.standard) -> Result[Array[RawImage], ImageError] {
        let data = try readImageFile(path);
        RawImage.decodeAll(data: data, options: options, formats: formats)
    }

    /// Encodes in the named format ("png"), converting first if the format
    /// can't store this layout.
    public func encoded(format name: String, options options: EncodeOptions = EncodeOptions(), formats formats: Formats = Formats.standard) -> Result[Array[UInt8], ImageError] {
        guard let .Some(format) = formats.named(name) else {
            return .Err(ImageError(kind: .unknownFormat, format: name, message: "no format named \(name)"));
        }
        encodeWith(format, self, options)
    }

    /// Saves in the format matching the path's extension.
    public func save(path path: String, options options: EncodeOptions = EncodeOptions(), formats formats: Formats = Formats.standard) -> Result[(), ImageError] {
        guard let .Some(format) = formats.forPath(path) else {
            return .Err(ImageError(kind: .unknownFormat, format: "", message: "no format for \(path)"));
        }
        let data = try encodeWith(format, self, options);
        writeImageFile(path, data)
    }
}

extend Image[P] {
    /// Decodes the first image in `data`, turned upright and converted to
    /// `P`. HDR images are tone mapped into integer pixel types.
    ///
    /// # Examples
    ///
    /// ```
    /// let image = try Image[Rgba8].decode(data: bytes);
    /// ```
    public static func decode(data data: Array[UInt8], options options: DecodeOptions = DecodeOptions(), formats formats: Formats = Formats.standard) -> Result[Image[P], ImageError] {
        var raw = try RawImage.decode(data: data, options: options, formats: formats);
        if options.applyOrientation { raw = raw.oriented(); }
        raw.converted[P](options: ConversionOptions())
    }

    /// Loads the first image in a file.
    ///
    /// # Examples
    ///
    /// ```
    /// let cat = try Image[Rgba8].load(path: "cat.png");
    /// ```
    public static func load(path path: String, options options: DecodeOptions = DecodeOptions(), formats formats: Formats = Formats.standard) -> Result[Image[P], ImageError] {
        let data = try readImageFile(path);
        Image[P].decode(data: data, options: options, formats: formats)
    }

    public func encoded(format name: String, options options: EncodeOptions = EncodeOptions(), formats formats: Formats = Formats.standard) -> Result[Array[UInt8], ImageError] {
        self.toRaw().encoded(format: name, options: options, formats: formats)
    }

    public func save(path path: String, options options: EncodeOptions = EncodeOptions(), formats formats: Formats = Formats.standard) -> Result[(), ImageError] {
        self.toRaw().save(path: path, options: options, formats: formats)
    }
}

extend ImageInfo {
    /// Describes every image in `data` (size, layout, color, orientation
    /// and metadata) without keeping pixels. Formats whose pixels can't be
    /// decoded yet (AVIF, HEIC, JPEG XL) still describe their images here.
    ///
    /// # Examples
    ///
    /// ```
    /// let infos = try ImageInfo.probe(data: bytes, formats: formats);
    /// print("\(infos(0).width) x \(infos(0).height)");
    /// ```
    public static func probe(data data: Array[UInt8], options options: DecodeOptions = DecodeOptions(), formats formats: Formats = Formats.standard) -> Result[Array[ImageInfo], ImageError] {
        guard let .Some(format) = formats.detect(data) else {
            return .Err(ImageError(kind: .unknownFormat, format: "", message: "no format recognizes this data"));
        }
        var decoder = format.makeDecoder(options);
        var sink: any ImageSink = InfoSink();
        let _ = try decoder.write(data, into: sink);
        try decoder.finish(into: sink);
        guard let .Some(collected) = sink as? InfoSink else {
            return .Err(corrupt(format.name, "lost the image descriptions"));
        }
        if collected.infos.count == 0 { return .Err(corrupt(format.name, "the file holds no images")); }
        .Ok(collected.infos)
    }

    /// Describes every image in a file; see `probe(data:)`.
    public static func probe(path path: String, options options: DecodeOptions = DecodeOptions(), formats formats: Formats = Formats.standard) -> Result[Array[ImageInfo], ImageError] {
        let data = try readImageFile(path);
        ImageInfo.probe(data: data, options: options, formats: formats)
    }
}

/// Records each image's `ImageInfo` and asks the decoder to skip its
/// pixels. Metadata found after the pixels is merged in at `endImage`.
///
/// # Examples
///
/// ```
/// var sink: any ImageSink = InfoSink();
/// var decoder = PngFormat().makeDecoder(DecodeOptions());
/// let _ = try decoder.write(bytes, into: sink);
/// try decoder.finish(into: sink);
/// ```
public struct InfoSink: ImageSink {
    /// One description per image, in file order.
    public var infos: Array[ImageInfo];

    public init() { self.infos = []; }

    public mutating func beginImage(index: Int64, info: ImageInfo) -> SinkChoice {
        self.infos.append(info);
        .skip
    }

    public mutating func receive(plane: Int64, region: Rect, data: Array[UInt8], strideBytes: Int64) {}

    public mutating func endImage(index: Int64, metadata: ImageMetadata) {
        if index < 0 or index >= self.infos.count { return; }
        let info = self.infos(index);
        // EXIF that arrives after the pixels (PNG eXIf after IDAT) can
        // orient the image; EXIF known up front was already weighed by the
        // decoder (HEIF, for one, ignores its orientation).
        var orientation = info.orientation;
        if let .Some(exif) = metadata.exif {
            if orientation == .normal and info.metadata.exif.isNone { orientation = exifOrientation(exif); }
        }
        self.infos(index) = ImageInfo(width: info.width, height: info.height, planes: info.planes, color: info.color, alpha: info.alpha, orientation: orientation, frame: info.frame, metadata: metadata);
    }
}

/// Runs a whole file through the decoder its magic bytes select.
func decodeImages(data: Array[UInt8], options: DecodeOptions, formats: Formats, firstOnly: Bool) -> Result[Array[RawImage], ImageError] {
    guard let .Some(format) = formats.detect(data) else {
        return .Err(ImageError(kind: .unknownFormat, format: "", message: "no format recognizes this data"));
    }
    var decoder = format.makeDecoder(options);
    var sink: any ImageSink = CollectingSink();
    if firstOnly { sink = CollectingSink(only: 0); }
    let _ = try decoder.write(data, into: sink);
    try decoder.finish(into: sink);
    guard let .Some(collected) = sink as? CollectingSink else {
        return .Err(corrupt(format.name, "lost the decoded images"));
    }
    if collected.images.count == 0 { return .Err(corrupt(format.name, "the file holds no images")); }
    .Ok(collected.images)
}

func encodeWith(format: any ImageFormat, image: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
    if image.isInterleaved and format.canEncode(image.layout) {
        return format.encode(image, options);
    }
    let layout = format.preferredLayout(for: image.layout);
    let converted = try image.converted(layout: layout, options: ConversionOptions());
    format.encode(converted, options)
}

func readImageFile(path: String) -> Result[Array[UInt8], ImageError] {
    match File.readBytes(Path(path)) {
        .Ok(data) => .Ok(data),
        .Err(e) => .Err(ImageError(kind: .io, format: "", message: "\(path): \(e.description())"))
    }
}

func writeImageFile(path: String, data: Array[UInt8]) -> Result[(), ImageError] {
    match File.writeBytes(Path(path), data.asSlice()) {
        .Ok(_) => .Ok(()),
        .Err(e) => .Err(ImageError(kind: .io, format: "", message: "\(path): \(e.description())"))
    }
}
