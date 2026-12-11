module images

// Animations: frames as a file stores them, and the compositing that
// turns them into full canvas images. Shared by every animated format
// (GIF, APNG, animated WebP), which only have to fill in `FrameInfo`.

/// An animated image: the frames as stored, each covering part of the
/// canvas, plus how to play them.
///
/// # Examples
///
/// ```
/// let animation = try Animation.load(path: "spinner.gif", formats: formats);
/// let frames = try animation.composited[Rgba8]();
/// for i in 0..<frames.count {
///     show(frames(i), for: animation.frames(i).frame?.durationMilliseconds);
/// }
/// ```
public struct Animation {
    public let width: Int64;
    public let height: Int64;
    /// Times to play; 0 loops forever.
    public let loopCount: Int64;
    /// Every frame, in order, as stored. A still image is one frame
    /// covering the canvas.
    public var frames: Array[RawImage];

    /// Gathers decoded frames. Images without `FrameInfo` (a still file)
    /// become frames covering the first image's size.
    public init(frames frames: Array[RawImage]) {
        var width: Int64 = 0;
        var height: Int64 = 0;
        // A still image plays once.
        var loopCount: Int64 = 1;
        if frames.count > 0 {
            let first = frames(0);
            width = first.width;
            height = first.height;
            if let .Some(info) = first.frame {
                width = info.canvasWidth;
                height = info.canvasHeight;
                loopCount = info.loopCount;
            }
        }
        self.width = width;
        self.height = height;
        self.loopCount = loopCount;
        var placed: [RawImage] = [];
        for frame in frames {
            var f = frame;
            var still = true;
            if let .Some(_) = f.frame { still = false; }
            if still {
                f.frame = .Some(FrameInfo(durationMilliseconds: 0, region: Rect(x: 0, y: 0, width: f.width, height: f.height), dispose: .none, blend: .source, canvasWidth: width, canvasHeight: height, loopCount: loopCount));
            }
            placed.append(f);
        }
        self.frames = placed;
    }

    /// An animation of whole-canvas frames shown for `durationMilliseconds`
    /// each, for encoding. The canvas is the first image's size.
    ///
    /// # Examples
    ///
    /// ```
    /// let animation = Animation(stills: [a.toRaw(), b.toRaw()], durationMilliseconds: 100);
    /// try animation.save(path: "out.gif", formats: formats);
    /// ```
    public init(stills stills: Array[RawImage], durationMilliseconds durationMilliseconds: Int64, loopCount loopCount: Int64 = 0) {
        var width: Int64 = 0;
        var height: Int64 = 0;
        if stills.count > 0 {
            width = stills(0).width;
            height = stills(0).height;
        }
        self.width = width;
        self.height = height;
        self.loopCount = loopCount;
        var placed: [RawImage] = [];
        for still in stills {
            var f = still;
            f.frame = .Some(FrameInfo(durationMilliseconds: durationMilliseconds, region: Rect(x: 0, y: 0, width: f.width, height: f.height), dispose: .none, blend: .source, canvasWidth: width, canvasHeight: height, loopCount: loopCount));
            placed.append(f);
        }
        self.frames = placed;
    }

    /// Decodes every frame in `data`.
    public static func decode(data data: Array[UInt8], options options: DecodeOptions = DecodeOptions(), formats formats: Formats = Formats.standard) -> Result[Animation, ImageError] {
        let frames = try RawImage.decodeAll(data: data, options: options, formats: formats);
        .Ok(Animation(frames: frames))
    }

    public static func load(path path: String, options options: DecodeOptions = DecodeOptions(), formats formats: Formats = Formats.standard) -> Result[Animation, ImageError] {
        let data = try readImageFile(path);
        Animation.decode(data: data, options: options, formats: formats)
    }

    /// Encodes every frame with the format named `name`.
    public func encoded(format name: String, options options: EncodeOptions = EncodeOptions(), formats formats: Formats = Formats.standard) -> Result[Array[UInt8], ImageError] {
        guard let .Some(format) = formats.named(name) else {
            return .Err(ImageError(kind: .unknownFormat, format: name, message: "no format named \(name)"));
        }
        format.encode(animation: self, options: options)
    }

    /// Saves every frame in the format matching the path's extension.
    public func save(path path: String, options options: EncodeOptions = EncodeOptions(), formats formats: Formats = Formats.standard) -> Result[(), ImageError] {
        guard let .Some(format) = formats.forPath(path) else {
            return .Err(ImageError(kind: .unknownFormat, format: "", message: "no format for \(path)"));
        }
        let data = try format.encode(animation: self, options: options);
        writeImageFile(path, data)
    }

    /// Every frame drawn onto the full canvas, in order.
    public func composited[P](options options: ConversionOptions = ConversionOptions()) -> Result[Array[Image[P]], ImageError] where P: Pixel {
        var compositor = FrameCompositor[P](width: self.width, height: self.height);
        var out: [Image[P]] = [];
        for frame in self.frames {
            out.append(try compositor.add(frame, options: options));
        }
        .Ok(out)
    }
}

/// Draws frames onto a canvas one at a time, applying each frame's
/// disposal before the next. Feed it frames straight from a sink to play
/// an animation without keeping them all.
///
/// # Examples
///
/// ```
/// var compositor = FrameCompositor[Rgba8](width: 320, height: 240);
/// let shown = try compositor.add(frame);
/// ```
public struct FrameCompositor[P] where P: Pixel {
    /// The canvas as of the last frame added.
    public var canvas: Image[P];
    /// The last frame's region and disposal, applied when the next arrives.
    var pendingRegion: Rect;
    var pendingDispose: FrameDispose;
    /// The canvas before the last frame, kept for `.previous`.
    var saved: Image[P]?;
    var count: Int64;

    /// A transparent canvas.
    public init(width width: Int64, height height: Int64) {
        self.canvas = Image[P](width: width, height: height);
        self.pendingRegion = Rect(x: 0, y: 0, width: 0, height: 0);
        self.pendingDispose = .none;
        self.saved = .None;
        self.count = 0;
    }

    /// Disposes of the previous frame, draws `frame` and returns the
    /// canvas as it should be shown.
    public mutating func add(frame: RawImage, options options: ConversionOptions = ConversionOptions()) -> Result[Image[P], ImageError] {
        self.disposePrevious();
        let image = try frame.converted[P](options: options);
        var region = Rect(x: 0, y: 0, width: frame.width, height: frame.height);
        var dispose = FrameDispose.none;
        var blend = FrameBlend.source;
        if let .Some(info) = frame.frame {
            region = Rect(x: info.region.x, y: info.region.y, width: frame.width, height: frame.height);
            dispose = info.dispose;
            blend = info.blend;
        }
        // APNG: a first frame can't restore what came before it.
        if dispose == .previous and self.count == 0 { dispose = .background; }
        if dispose == .previous { self.saved = .Some(self.canvas); }
        self.drawFrame(image, region, blend);
        self.pendingRegion = region;
        self.pendingDispose = dispose;
        self.count = self.count + 1;
        .Ok(self.canvas)
    }

    mutating func disposePrevious() {
        if self.pendingDispose == .background {
            self.canvas.fill(rect: self.pendingRegion, with: P.fromRgbaF32(RgbaF32(r: 0.0, g: 0.0, b: 0.0, a: 0.0)));
        }
        if self.pendingDispose == .previous {
            if let .Some(before) = self.saved { self.canvas = before; }
            self.saved = .None;
        }
        self.pendingDispose = .none;
    }

    /// Copies or blends `image` onto the canvas at `region`, clipped. Blending
    /// is straight alpha in the stored encoding, as GIF and APNG specify.
    mutating func drawFrame(image: Image[P], region: Rect, blend: FrameBlend) {
        let area = clampRect(region, self.canvas.width, self.canvas.height);
        for y in area.y..<(area.y + area.height) {
            for x in area.x..<(area.x + area.width) {
                let pixel = image(x - region.x, y - region.y);
                if blend == .source {
                    self.canvas(x, y) = pixel;
                    continue;
                }
                let s = pixel.toRgbaF32();
                if s.a >= 1.0 {
                    self.canvas(x, y) = pixel;
                    continue;
                }
                if s.a <= 0.0 { continue; }
                let d = self.canvas(x, y).toRgbaF32();
                let a = s.a + d.a * (1.0 - s.a);
                let k = d.a * (1.0 - s.a);
                self.canvas(x, y) = P.fromRgbaF32(RgbaF32(r: (s.r * s.a + d.r * k) / a, g: (s.g * s.a + d.g * k) / a, b: (s.b * s.a + d.b * k) / a, a: a));
            }
        }
    }
}
