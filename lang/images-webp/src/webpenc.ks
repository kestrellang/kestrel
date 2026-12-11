module images.webp

import images.(Image, Rgba8, RawImage, EncodeOptions, ImageError, ConversionOptions, FrameDispose, FrameBlend, FrameCompositor, ImageMetadata)

// The RIFF writer: a plain VP8L file for a still without metadata, and an
// extended file (VP8X, then ICCP, ANIM and ANMF frames or the image, then
// EXIF and XMP) otherwise.

func webpEncodeError(message: String) -> ImageError { ImageError(kind: .unsupported, format: "webp", message: message) }

/// ARGB pixels from an rgba8 image.
func argbPixels(image: Image[Rgba8]) -> Array[UInt32] {
    var out = Array[UInt32](repeating: 0, count: image.width * image.height);
    for y in 0..<image.height {
        for x in 0..<image.width {
            let at = (y * image.stride + x) * 4;
            let r = Int64(from: image.bytes(at));
            let g = Int64(from: image.bytes(at + 1));
            let b = Int64(from: image.bytes(at + 2));
            let a = Int64(from: image.bytes(at + 3));
            out(y * image.width + x) = UInt32(truncating: (a << 24) | (r << 16) | (g << 8) | b);
        }
    }
    out
}

func losslessFor(image: Image[Rgba8]) -> Result[Array[UInt8], ImageError] {
    if image.width > 16384 or image.height > 16384 {
        return .Err(webpEncodeError("WebP images are at most 16384 pixels on a side"));
    }
    .Ok(encodeLossless(argbPixels(image), image.width, image.height))
}

func putLittle(mutating out: Array[UInt8], value: Int64, bytes: Int64) {
    for i in 0..<bytes { out.append(UInt8(truncating: value >> (8 * i))); }
}

func appendFourCC(mutating out: Array[UInt8], code: String) {
    for b in code.bytes { out.append(b); }
}

/// A chunk: code, size, payload, and a pad byte when the size is odd.
func appendChunk(mutating out: Array[UInt8], code: String, payload: Array[UInt8]) {
    appendFourCC(out, code);
    putLittle(out, payload.count, 4);
    out.append(contentsOf: payload);
    if (payload.count & 1) == 1 { out.append(0); }
}

func riff(body: Array[UInt8]) -> Array[UInt8] {
    var out: [UInt8] = [];
    appendFourCC(out, "RIFF");
    putLittle(out, body.count + 4, 4);
    appendFourCC(out, "WEBP");
    out.append(contentsOf: body);
    out
}

/// The VP8X chunk's payload.
func extendedHeader(width: Int64, height: Int64, metadata: ImageMetadata, alpha: Bool, animated: Bool) -> Array[UInt8] {
    var flags: Int64 = 0;
    if let .Some(_) = metadata.iccProfile { flags = flags | 0x20; }
    if alpha { flags = flags | 0x10; }
    if let .Some(_) = metadata.exif { flags = flags | 0x08; }
    if let .Some(_) = metadata.xmp { flags = flags | 0x04; }
    if animated { flags = flags | 0x02; }
    var out: [UInt8] = [];
    putLittle(out, flags, 4);
    putLittle(out, width - 1, 3);
    putLittle(out, height - 1, 3);
    out
}

func hasMetadata(metadata: ImageMetadata) -> Bool {
    if let .Some(_) = metadata.iccProfile { return true; }
    if let .Some(_) = metadata.exif { return true; }
    if let .Some(_) = metadata.xmp { return true; }
    false
}

func appendTrailingMetadata(mutating out: Array[UInt8], metadata: ImageMetadata) {
    if let .Some(exif) = metadata.exif { appendChunk(out, "EXIF", exif); }
    if let .Some(xmp) = metadata.xmp {
        var bytes: [UInt8] = [];
        for b in xmp.bytes { bytes.append(b); }
        appendChunk(out, "XMP ", bytes);
    }
}

func anyAlpha(image: Image[Rgba8]) -> Bool {
    var i: Int64 = 3;
    while i < image.bytes.count {
        if image.bytes(i) != 255 { return true; }
        i = i + 4;
    }
    false
}

/// A still image.
func encodeWebpStill(raw: RawImage, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
    let image = try raw.converted[Rgba8](options: ConversionOptions());
    let bitstream = try losslessFor(image);
    var metadata = ImageMetadata();
    if options.keepMetadata { metadata = raw.metadata; }
    var body: [UInt8] = [];
    if not hasMetadata(metadata) {
        appendChunk(body, "VP8L", bitstream);
        return .Ok(riff(body));
    }
    appendChunk(body, "VP8X", extendedHeader(image.width, image.height, metadata, anyAlpha(image), false));
    if let .Some(icc) = metadata.iccProfile { appendChunk(body, "ICCP", icc); }
    appendChunk(body, "VP8L", bitstream);
    appendTrailingMetadata(body, metadata);
    .Ok(riff(body))
}

/// An animation. Frames keep their regions unless one needs what WebP
/// can't say (restoring the previous canvas, or an odd offset); then every
/// frame is composited and stored whole.
func encodeWebpAnimation(frames: Array[RawImage], width: Int64, height: Int64, loopCount: Int64, options: EncodeOptions) -> Result[Array[UInt8], ImageError] {
    if frames.count == 0 { return .Err(webpEncodeError("no frames to write")); }
    if width < 1 or height < 1 or width > 16384 or height > 16384 {
        return .Err(webpEncodeError("WebP canvases are 1 to 16384 pixels on a side"));
    }
    var whole = false;
    for frame in frames {
        if let .Some(info) = frame.frame {
            if info.dispose == .previous or (info.region.x & 1) == 1 or (info.region.y & 1) == 1 { whole = true; }
        }
    }
    var compositor = FrameCompositor[Rgba8](width: width, height: height);
    var chunks: [UInt8] = [];
    var alpha = false;
    for frame in frames {
        var x: Int64 = 0;
        var y: Int64 = 0;
        var duration: Int64 = 0;
        var flags: Int64 = 0;
        var image = try frame.converted[Rgba8](options: ConversionOptions());
        if let .Some(info) = frame.frame {
            x = info.region.x;
            y = info.region.y;
            duration = info.durationMilliseconds;
            if info.dispose == .background { flags = flags | 1; }
            if info.blend == .source { flags = flags | 2; }
        }
        if whole {
            image = try compositor.add(frame);
            x = 0;
            y = 0;
            flags = 2;
        }
        if duration > 0xFFFFFF { duration = 0xFFFFFF; }
        // The canvas shows transparency through alpha, uncovered areas
        // and areas cleared by disposal; readers drop alpha without the flag.
        if anyAlpha(image) or image.width < width or image.height < height or (flags & 1) == 1 { alpha = true; }
        let bitstream = try losslessFor(image);
        var payload: [UInt8] = [];
        putLittle(payload, x / 2, 3);
        putLittle(payload, y / 2, 3);
        putLittle(payload, image.width - 1, 3);
        putLittle(payload, image.height - 1, 3);
        putLittle(payload, duration, 3);
        payload.append(UInt8(truncating: flags));
        appendChunk(payload, "VP8L", bitstream);
        appendChunk(chunks, "ANMF", payload);
    }
    var metadata = ImageMetadata();
    if options.keepMetadata { metadata = frames(0).metadata; }
    var body: [UInt8] = [];
    appendChunk(body, "VP8X", extendedHeader(width, height, metadata, alpha, true));
    if let .Some(icc) = metadata.iccProfile { appendChunk(body, "ICCP", icc); }
    // Background color (unused by browsers) and the loop count.
    var anim: [UInt8] = [0, 0, 0, 0];
    var loops = loopCount;
    if loops > 65535 { loops = 0; }
    putLittle(anim, loops, 2);
    appendChunk(body, "ANIM", anim);
    body.append(contentsOf: chunks);
    appendTrailingMetadata(body, metadata);
    .Ok(riff(body))
}
